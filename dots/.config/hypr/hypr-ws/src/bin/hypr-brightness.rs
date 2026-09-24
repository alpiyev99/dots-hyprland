use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashSet};
use std::env;
use std::fs;
use std::io::{self, BufRead, BufReader};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::process::{exit, Command};
use std::thread;
use std::time::{Duration, SystemTime};

#[derive(Debug, Clone)]
struct DdcDisplay {
    connector: String,
    bus: String,
    hypr_id: Option<String>,
    monitor_id: Option<String>,
}

#[derive(Debug, Clone, Deserialize)]
struct HyprMonitor {
    name: String,
    #[serde(default)]
    description: String,
    #[serde(default)]
    make: String,
    #[serde(default)]
    model: String,
    #[serde(default)]
    serial: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default, PartialEq, Eq)]
struct BrightnessState {
    #[serde(default = "default_version")]
    version: u8,
    #[serde(default)]
    displays: BTreeMap<String, u32>,
}

fn default_version() -> u8 {
    1
}

fn run_output(cmd: &str, args: &[&str]) -> Option<String> {
    let out = Command::new(cmd).args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn hypr_monitor_ids() -> BTreeMap<String, String> {
    let Some(output) = run_output("hyprctl", &["-j", "monitors"]) else {
        return BTreeMap::new();
    };

    serde_json::from_str::<Vec<HyprMonitor>>(&output)
        .ok()
        .into_iter()
        .flatten()
        .filter_map(|monitor| {
            let stable = if !monitor.description.trim().is_empty() {
                monitor.description.trim().to_string()
            } else {
                [
                    monitor.make.trim(),
                    monitor.model.trim(),
                    monitor.serial.trim(),
                ]
                .into_iter()
                .filter(|part| !part.is_empty())
                .collect::<Vec<_>>()
                .join(" ")
            };

            if stable.is_empty() {
                None
            } else {
                Some((monitor.name, stable))
            }
        })
        .collect()
}

fn detect_displays() -> Vec<DdcDisplay> {
    let Some(output) = run_output("ddcutil", &["detect", "--brief"]) else {
        return Vec::new();
    };
    let hypr_ids = hypr_monitor_ids();

    output
        .split("\n\n")
        .filter_map(|block| {
            let mut connector = None;
            let mut bus = None;
            let mut monitor_id = None;

            for line in block.lines().map(str::trim) {
                if let Some(value) = line.strip_prefix("DRM connector:") {
                    let trimmed = value.trim();
                    let normalized = trimmed
                        .split_once('-')
                        .map(|(_, rest)| rest)
                        .unwrap_or(trimmed)
                        .to_string();
                    connector = Some(normalized);
                } else if let Some(value) = line.strip_prefix("I2C bus:") {
                    let trimmed = value.trim();
                    if let Some((_, suffix)) = trimmed.rsplit_once("i2c-") {
                        bus = Some(suffix.to_string());
                    }
                } else if let Some(value) = line.strip_prefix("Monitor:") {
                    let trimmed = value.trim();
                    if !trimmed.is_empty() {
                        monitor_id = Some(trimmed.to_string());
                    }
                }
            }

            match (connector, bus) {
                (Some(connector), Some(bus)) => Some(DdcDisplay {
                    hypr_id: hypr_ids.get(&connector).cloned(),
                    connector,
                    bus,
                    monitor_id,
                }),
                _ => None,
            }
        })
        .collect()
}

fn hypr_runtime_dir() -> PathBuf {
    env::var("XDG_RUNTIME_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|_| PathBuf::from(format!("/run/user/{}", unsafe { libc::geteuid() })))
}

fn hypr_socket2_path() -> Option<PathBuf> {
    let hypr_dir = hypr_runtime_dir().join("hypr");

    if let Ok(signature) = env::var("HYPRLAND_INSTANCE_SIGNATURE") {
        let candidate = hypr_dir.join(signature).join(".socket2.sock");
        if candidate.exists() {
            return Some(candidate);
        }
    }

    fs::read_dir(&hypr_dir)
        .ok()?
        .filter_map(|entry| {
            let entry = entry.ok()?;
            let candidate = entry.path().join(".socket2.sock");
            let modified = fs::metadata(&candidate)
                .ok()?
                .modified()
                .unwrap_or(SystemTime::UNIX_EPOCH);
            Some((modified, candidate))
        })
        .max_by_key(|(modified, _)| *modified)
        .map(|(_, candidate)| candidate)
}

fn connect_hypr_events(read_timeout: Duration) -> Option<BufReader<UnixStream>> {
    let socket_path = hypr_socket2_path()?;
    let stream = UnixStream::connect(socket_path).ok()?;
    stream.set_read_timeout(Some(read_timeout)).ok()?;
    Some(BufReader::new(stream))
}

fn read_hypr_event(reader: &mut BufReader<UnixStream>) -> io::Result<Option<String>> {
    let mut line = String::new();

    match reader.read_line(&mut line) {
        Ok(0) => Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "hyprland event socket closed",
        )),
        Ok(_) => Ok(Some(line.trim().to_string())),
        Err(err)
            if matches!(
                err.kind(),
                io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
            ) =>
        {
            Ok(None)
        }
        Err(err) => Err(err),
    }
}

fn hypr_event_requires_refresh(event: &str) -> bool {
    let name = event
        .split_once(">>")
        .map(|(name, _)| name)
        .unwrap_or(event)
        .trim();

    name.contains("monitor") || matches!(name, "configreloaded" | "ready")
}

fn parse_vcp_value(output: &str) -> Option<(u32, u32)> {
    let values: Vec<u32> = output
        .split_whitespace()
        .filter_map(|token| token.parse::<u32>().ok())
        .collect();

    if values.len() < 3 {
        return None;
    }

    let current = values[values.len() - 2];
    let max = values[values.len() - 1];
    Some((current, max))
}

fn read_brightness(bus: &str) -> Option<(u32, u32)> {
    let output = run_output("ddcutil", &["-b", bus, "getvcp", "10", "--brief"])?;
    parse_vcp_value(&output)
}

fn set_brightness(bus: &str, target: u32) -> bool {
    Command::new("ddcutil")
        .args(["-b", bus, "setvcp", "10", &target.to_string()])
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

fn clamp_target(target: i32, max: u32) -> u32 {
    target.max(1).min(max as i32) as u32
}

fn min_restore_brightness() -> u32 {
    env::var("HYPR_BRIGHTNESS_MIN_RESTORE")
        .ok()
        .and_then(|value| value.parse::<u32>().ok())
        .unwrap_or(20)
        .max(1)
}

fn state_path() -> PathBuf {
    if let Ok(path) = env::var("HYPR_BRIGHTNESS_STATE_FILE") {
        return PathBuf::from(path);
    }

    let base = env::var("XDG_STATE_HOME")
        .map(PathBuf::from)
        .or_else(|_| env::var("HOME").map(|home| PathBuf::from(home).join(".local/state")))
        .unwrap_or_else(|_| PathBuf::from("/tmp"));

    base.join("hypr/brightness.json")
}

fn load_state() -> BrightnessState {
    let path = state_path();
    fs::read_to_string(path)
        .ok()
        .and_then(|text| serde_json::from_str::<BrightnessState>(&text).ok())
        .unwrap_or_else(|| BrightnessState {
            version: default_version(),
            displays: BTreeMap::new(),
        })
}

fn save_state(state: &BrightnessState) -> bool {
    let path = state_path();
    let Some(parent) = path.parent() else {
        return false;
    };

    if fs::create_dir_all(parent).is_err() {
        return false;
    }

    let temp = path.with_extension("json.tmp");
    let Ok(serialized) = serde_json::to_string_pretty(state) else {
        return false;
    };

    if fs::write(&temp, serialized).is_err() {
        return false;
    }

    fs::rename(temp, path).is_ok()
}

fn display_state_keys(display: &DdcDisplay) -> Vec<String> {
    let mut keys = Vec::with_capacity(3);

    if let Some(hypr_id) = display.hypr_id.as_deref().map(str::trim) {
        if !hypr_id.is_empty() {
            keys.push(hypr_id.to_string());
        }
    }

    if let Some(monitor_id) = display.monitor_id.as_deref().map(str::trim) {
        if !monitor_id.is_empty() && !keys.iter().any(|key| key == monitor_id) {
            keys.push(monitor_id.to_string());
        }
    }

    if !keys.iter().any(|key| key == &display.connector) {
        keys.push(display.connector.clone());
    }

    keys
}

fn state_brightness_for_display(state: &BrightnessState, display: &DdcDisplay) -> Option<u32> {
    display_state_keys(display)
        .into_iter()
        .find_map(|key| state.displays.get(&key).copied())
}

fn write_display_brightness(
    state: &mut BrightnessState,
    display: &DdcDisplay,
    brightness: u32,
) -> bool {
    let mut changed = false;

    for key in display_state_keys(display) {
        if state.displays.get(&key).copied() != Some(brightness) {
            state.displays.insert(key, brightness);
            changed = true;
        }
    }

    changed
}

fn current_brightness_map(displays: &[DdcDisplay]) -> BTreeMap<String, u32> {
    let mut map = BTreeMap::new();

    for display in displays {
        if let Some((current, _)) = read_brightness(&display.bus) {
            for key in display_state_keys(display) {
                map.insert(key, current);
            }
        }
    }

    map
}

fn restore_displays(
    displays: &[DdcDisplay],
    state: &BrightnessState,
    only_new: Option<&HashSet<String>>,
) {
    for display in displays {
        if let Some(seen) = only_new {
            if seen.contains(&display.connector) {
                continue;
            }
        }

        let Some(target) = state_brightness_for_display(state, display) else {
            continue;
        };

        let Some((current, max)) = read_brightness(&display.bus) else {
            continue;
        };

        let desired = target.min(max).max(min_restore_brightness());
        if current != desired {
            let _ = set_brightness(&display.bus, desired);
        }
    }
}

fn merge_current_into_state(state: &mut BrightnessState, current: BTreeMap<String, u32>) -> bool {
    let mut changed = false;

    for (connector, brightness) in current {
        if state.displays.get(&connector).copied() != Some(brightness) {
            state.displays.insert(connector, brightness);
            changed = true;
        }
    }

    if changed {
        state.version = default_version();
    }

    changed
}

fn sync_displays(
    state: &mut BrightnessState,
    restored_once: &mut bool,
    seen_connectors: &mut HashSet<String>,
) {
    let displays = detect_displays();
    if displays.is_empty() {
        seen_connectors.clear();
        *restored_once = false;
        return;
    }

    let settle = Duration::from_millis(400);

    if !*restored_once {
        if state.displays.is_empty() {
            let current = current_brightness_map(&displays);
            if !current.is_empty() && merge_current_into_state(state, current) {
                let _ = save_state(state);
            }
        } else {
            restore_displays(&displays, state, None);
            thread::sleep(settle);
        }
        *restored_once = true;
    } else {
        restore_displays(&displays, state, Some(seen_connectors));
        thread::sleep(settle);
    }

    let current = current_brightness_map(&displays);
    if !current.is_empty() && merge_current_into_state(state, current) {
        let _ = save_state(state);
    }

    *seen_connectors = displays
        .into_iter()
        .map(|display| display.connector)
        .collect();
}

fn cmd_once(target: u32) {
    let displays = detect_displays();
    if displays.is_empty() {
        eprintln!("hypr-brightness: no DDC displays found");
        exit(1);
    }

    let mut state = load_state();
    let mut changed = 0usize;

    for display in displays {
        let max = read_brightness(&display.bus)
            .map(|(_, max)| max)
            .unwrap_or(100);
        let desired = target.min(max).max(1);
        if set_brightness(&display.bus, desired) {
            write_display_brightness(&mut state, &display, desired);
            changed += 1;
        }
    }

    let _ = save_state(&state);

    if changed == 0 {
        eprintln!("hypr-brightness: no DDC displays updated");
        exit(1);
    }
}

fn cmd_restore() {
    let displays = detect_displays();
    if displays.is_empty() {
        eprintln!("hypr-brightness: no DDC displays found");
        exit(1);
    }

    let state = load_state();
    if state.displays.is_empty() {
        eprintln!("hypr-brightness: no saved brightness state");
        exit(1);
    }

    restore_displays(&displays, &state, None);
}

fn cmd_remember() {
    let displays = detect_displays();
    if displays.is_empty() {
        eprintln!("hypr-brightness: no DDC displays found");
        exit(1);
    }

    let current = current_brightness_map(&displays);
    if current.is_empty() {
        eprintln!("hypr-brightness: no DDC brightness values read");
        exit(1);
    }

    let mut state = load_state();
    let _ = merge_current_into_state(&mut state, current);
    let _ = save_state(&state);
}

fn cmd_watch(interval_ms: u64) {
    let interval = Duration::from_millis(interval_ms.max(250));
    let mut restored_once = false;
    let mut seen_connectors: HashSet<String> = HashSet::new();
    let mut state = load_state();
    let mut hypr_events = None;

    sync_displays(&mut state, &mut restored_once, &mut seen_connectors);

    loop {
        if hypr_events.is_none() {
            hypr_events = connect_hypr_events(interval);
            if hypr_events.is_none() {
                thread::sleep(interval);
                continue;
            }
        }

        let should_refresh = match read_hypr_event(hypr_events.as_mut().unwrap()) {
            Ok(Some(event)) => hypr_event_requires_refresh(&event),
            Ok(None) => false,
            Err(_) => {
                hypr_events = None;
                true
            }
        };

        if should_refresh {
            sync_displays(&mut state, &mut restored_once, &mut seen_connectors);
        }
    }
}

fn cmd_step(delta: i32) {
    let displays = detect_displays();
    if displays.is_empty() {
        eprintln!("hypr-brightness: no DDC displays found");
        exit(1);
    }

    let mut state = load_state();
    let mut changed = 0usize;

    for display in displays {
        let Some((current, max)) = read_brightness(&display.bus) else {
            eprintln!(
                "hypr-brightness: failed to read brightness for {}",
                display.connector
            );
            continue;
        };

        let new_value = clamp_target(current as i32 + delta, max);
        if set_brightness(&display.bus, new_value) {
            write_display_brightness(&mut state, &display, new_value);
            changed += 1;
        }
    }

    state.version = default_version();
    let _ = save_state(&state);

    if changed == 0 {
        eprintln!("hypr-brightness: no DDC displays updated");
        exit(1);
    }
}

fn parse_u32_arg(args: &[String], index: usize, usage: &str, default: Option<u32>) -> u32 {
    match args.get(index) {
        Some(value) => value.parse::<u32>().unwrap_or_else(|_| {
            eprintln!("{usage}");
            exit(1);
        }),
        None => default.unwrap_or_else(|| {
            eprintln!("{usage}");
            exit(1);
        }),
    }
}

fn parse_i32_arg(args: &[String], index: usize, usage: &str) -> i32 {
    args.get(index)
        .and_then(|value| value.parse::<i32>().ok())
        .unwrap_or_else(|| {
            eprintln!("{usage}");
            exit(1);
        })
}

fn usage() -> ! {
    eprintln!(
        "usage: hypr-brightness <once [target=100] | restore | remember | watch [interval-ms=1500] | step <delta>>"
    );
    exit(1);
}

fn main() {
    let args: Vec<String> = env::args().collect();

    match args.get(1).map(String::as_str) {
        Some("once") => {
            let target = parse_u32_arg(
                &args,
                2,
                "usage: hypr-brightness once [target=100]",
                Some(100),
            );
            cmd_once(target.max(1));
        }
        Some("restore") => {
            cmd_restore();
        }
        Some("remember") => {
            cmd_remember();
        }
        Some("watch") => {
            let interval = parse_u32_arg(
                &args,
                2,
                "usage: hypr-brightness watch [interval-ms=1500]",
                Some(1500),
            );
            cmd_watch(interval as u64);
        }
        Some("step") => {
            let delta = parse_i32_arg(&args, 2, "usage: hypr-brightness step <delta>");
            cmd_step(delta);
        }
        _ => usage(),
    }
}
