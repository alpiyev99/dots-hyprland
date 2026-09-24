use serde::Deserialize;
use std::env;
use std::fs;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::os::unix::io::AsRawFd;
use std::os::unix::net::UnixStream;
use std::process::{exit, Command};
use std::thread;
use std::time::Duration;
use std::time::{SystemTime, UNIX_EPOCH};

const RANGE_SIZE: i32 = 10;
const ROOT_STRIDE: i32 = 10000;

#[derive(Deserialize, Clone)]
struct WsRef {
    id: i32,
}

#[derive(Deserialize, Clone)]
struct Monitor {
    id: i32,
    name: String,
    x: i32,
    y: i32,
    #[serde(rename = "activeWorkspace")]
    active_workspace: WsRef,
    focused: bool,
}

fn hyprctl_json<T: serde::de::DeserializeOwned>(cmd: &str) -> Option<T> {
    let out = Command::new("hyprctl").args(["-j", cmd]).output().ok()?;
    serde_json::from_slice(&out.stdout).ok()
}

fn hyprctl_batch(batch: &str) {
    let _ = Command::new("hyprctl").args(["--batch", batch]).output();
}

fn cursorpos() -> Option<(i32, i32)> {
    let out = Command::new("hyprctl").arg("cursorpos").output().ok()?;
    let s = String::from_utf8_lossy(&out.stdout);
    let (x, y) = s.trim().split_once(',')?;
    Some((x.trim().parse().ok()?, y.trim().parse().ok()?))
}

fn get_monitors() -> Vec<Monitor> {
    hyprctl_json::<Vec<Monitor>>("monitors").unwrap_or_default()
}

#[derive(Deserialize)]
struct WorkspaceInfo {
    id: i32,
    lastwindow: String,
}

// Адрес окна, которое было в фокусе при последнем уходе с воркспейса.
fn last_window_address(ws: i32) -> Option<String> {
    let workspaces: Vec<WorkspaceInfo> = hyprctl_json("workspaces")?;
    workspaces
        .into_iter()
        .find(|w| w.id == ws)
        .map(|w| w.lastwindow)
        .filter(|addr| addr.starts_with("0x") && addr != "0x0")
}

fn monitor_rank(name: &str) -> i32 {
    match name {
        "DP-1" => 0,
        "HDMI-A-1" => 1,
        _ => 100,
    }
}

fn get_ordered_monitors() -> Vec<Monitor> {
    let mut mons = get_monitors();
    mons.sort_by(|a, b| {
        (monitor_rank(&a.name), a.x, a.y, a.id, &a.name)
            .cmp(&(monitor_rank(&b.name), b.x, b.y, b.id, &b.name))
    });
    mons
}

fn focused_monitor<'a>(mons: &'a [Monitor]) -> Option<&'a Monitor> {
    mons.iter().find(|m| m.focused).or_else(|| mons.first())
}

fn monitor_index_by_name(mons: &[Monitor], name: &str) -> Option<i32> {
    mons.iter().position(|m| m.name == name).map(|idx| idx as i32)
}

fn root_for_monitor_local(monitor_index: i32, local_index: i32) -> i32 {
    monitor_index * RANGE_SIZE + local_index
}

fn root_id_for_workspace(ws: i32) -> Option<i32> {
    if ws < 1 {
        return None;
    }
    Some((ws - 1).rem_euclid(ROOT_STRIDE) + 1)
}

fn local_index_for(ws: i32) -> Option<i32> {
    let root = root_id_for_workspace(ws)?;
    Some((root - 1).rem_euclid(RANGE_SIZE) + 1)
}

fn monitor_index_for_workspace(ws: i32) -> Option<i32> {
    let root = root_id_for_workspace(ws)?;
    Some((root - 1) / RANGE_SIZE)
}

fn hyprland_socket2_path() -> Option<String> {
    let his = env::var("HYPRLAND_INSTANCE_SIGNATURE").ok()?;
    let rt = env::var("XDG_RUNTIME_DIR").ok()?;
    Some(format!("{rt}/hypr/{his}/.socket2.sock"))
}

fn wrap(local: i32, step: i32) -> i32 {
    ((local - 1 + step) % RANGE_SIZE + RANGE_SIZE) % RANGE_SIZE + 1
}

fn is_async_mode() -> bool {
    let home = env::var("HOME").unwrap_or_default();
    let dir = env::var("XDG_CONFIG_HOME").unwrap_or_else(|_| format!("{home}/.config"));
    let content = fs::read_to_string(format!("{dir}/hypr/workspace_mode.conf")).unwrap_or_default();
    for line in content.lines() {
        if let Some(v) = line.trim().strip_prefix("ASYNCHRONE_WORKSPACES=") {
            let v = v
                .trim_matches(|c: char| c == '"' || c == '\'')
                .to_ascii_lowercase();
            return matches!(v.as_str(), "true" | "1" | "yes" | "on");
        }
    }
    true
}

fn now_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
}

fn apply_workspace_targets(targets: &[(String, i32)]) {
    let cursor = cursorpos();
    let mons = get_ordered_monitors();
    if mons.is_empty() || targets.is_empty() {
        return;
    }

    let focused_name = focused_monitor(&mons)
        .map(|m| m.name.as_str())
        .unwrap_or("");

    // Окно, которое было в фокусе при последнем уходе с целевого воркспейса
    // фокусного монитора: movecursor + follow_mouse иначе оставляют фокус
    // на чём попало (или ни на чём).
    let refocus = targets
        .iter()
        .find(|(name, _)| name == focused_name)
        .and_then(|(_, ws)| last_window_address(*ws));

    let mut commands = Vec::with_capacity(targets.len() + 3);
    for (name, workspace) in targets {
        commands.push(format!("dispatch focusmonitor {}; dispatch workspace {}", name, workspace));
    }

    if !focused_name.is_empty() {
        commands.push(format!("dispatch focusmonitor {focused_name}"));
    }
    if let Some((x, y)) = cursor {
        commands.push(format!("dispatch movecursor {x} {y}"));
    }
    if let Some(addr) = refocus {
        commands.push(format!("dispatch focuswindow address:{addr}"));
    }

    hyprctl_batch(&commands.join("; "));
}

fn apply_synced_workspace_targets(local_index: i32) {
    let mons = get_ordered_monitors();
    if mons.is_empty() {
        return;
    }

    let targets: Vec<(String, i32)> = mons
        .iter()
        .enumerate()
        .map(|(idx, mon)| (mon.name.clone(), root_for_monitor_local(idx as i32, local_index)))
        .collect();

    apply_workspace_targets(&targets);
}

fn resync_from_current_state() {
    if is_async_mode() {
        return;
    }

    let mons = get_ordered_monitors();
    if mons.len() < 2 {
        return;
    }

    let Some(source_ws) = focused_monitor(&mons).map(|m| m.active_workspace.id) else {
        return;
    };
    let Some(local_index) = local_index_for(source_ws) else {
        return;
    };

    let already_synced = mons.iter().enumerate().all(|(idx, mon)| {
        mon.active_workspace.id == root_for_monitor_local(idx as i32, local_index)
    });

    if !already_synced {
        apply_synced_workspace_targets(local_index);
    }
}

fn cmd_monitor(dispatch: &str, mode: &str, value: i32) {
    let mons = get_ordered_monitors();
    let Some(focused) = focused_monitor(&mons) else {
        return;
    };
    let monitor_index = monitor_index_by_name(&mons, &focused.name).unwrap_or(0);
    let current_local = local_index_for(focused.active_workspace.id).unwrap_or(1);

    let target_local = match mode {
        "num" if (1..=RANGE_SIZE).contains(&value) => value,
        "rel" => wrap(current_local, value),
        _ => exit(1),
    };

    if !is_async_mode() && dispatch == "workspace" {
        apply_synced_workspace_targets(target_local);
        return;
    }

    let target_root = root_for_monitor_local(monitor_index, target_local);
    hyprctl_batch(&format!("dispatch {dispatch} {target_root}"));
}

fn cmd_select(workspace: i32) {
    if workspace < 1 {
        exit(1);
    }

    let Some(local_index) = local_index_for(workspace) else {
        exit(1);
    };

    if is_async_mode() {
        let mons = get_ordered_monitors();
        let Some(focused) = focused_monitor(&mons) else {
            return;
        };
        let monitor_index = monitor_index_for_workspace(workspace)
            .or_else(|| monitor_index_by_name(&mons, &focused.name))
            .unwrap_or(0);

        let Some(target_monitor) = mons.get(monitor_index as usize) else {
            return;
        };

        let target_root = root_for_monitor_local(monitor_index, local_index);
        apply_workspace_targets(&[(target_monitor.name.clone(), target_root)]);
        return;
    }

    apply_synced_workspace_targets(local_index);
}

fn cmd_scroll(dir: &str) {
    if dir != "next" && dir != "prev" {
        return;
    }

    let stamp = now_ms();
    let rt = env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| "/tmp".into());
    let path = format!("{rt}/hypr_scroll_ws_state");

    let mut file = match std::fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .open(&path)
    {
        Ok(f) => f,
        Err(_) => return,
    };

    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } != 0 {
        return;
    }

    let mut buf = String::new();
    let _ = file.read_to_string(&mut buf);

    let mut parts = buf.trim().split_whitespace();
    let last_ts: u128 = parts.next().and_then(|s| s.parse().ok()).unwrap_or(0);
    let last_dir = parts.next().unwrap_or("");

    let delta = stamp.saturating_sub(last_ts);
    let step: i32 = if last_dir == dir && delta < 250 {
        3
    } else if last_dir == dir && delta < 600 {
        2
    } else {
        1
    };

    let _ = file.seek(SeekFrom::Start(0));
    let _ = file.set_len(0);
    let _ = write!(file, "{stamp} {dir}");

    let rel = if dir == "next" { step } else { -step };
    cmd_monitor("workspace", "rel", rel);
}

fn cmd_switch(step: i32) {
    if is_async_mode() {
        cmd_monitor("workspace", "rel", step);
        return;
    }

    let mons = get_ordered_monitors();
    let Some(source) = focused_monitor(&mons) else {
        return;
    };

    let current_local = local_index_for(source.active_workspace.id).unwrap_or(1);
    let target_local = wrap(current_local, step);
    apply_synced_workspace_targets(target_local);
}

fn cmd_watch() {
    loop {
        let Some(path) = hyprland_socket2_path() else {
            thread::sleep(Duration::from_secs(1));
            continue;
        };

        let stream = match UnixStream::connect(&path) {
            Ok(s) => s,
            Err(_) => {
                thread::sleep(Duration::from_secs(1));
                continue;
            }
        };

        resync_from_current_state();

        let reader = BufReader::new(stream);
        for line in reader.lines() {
            let Ok(line) = line else {
                break;
            };

            if line.starts_with("workspacev2>>")
                || line.starts_with("focusedmonv2>>")
                || line.starts_with("createworkspacev2>>")
                || line.starts_with("moveworkspacev2>>")
                || line.starts_with("destroyworkspacev2>>")
            {
                resync_from_current_state();
            }
        }

        thread::sleep(Duration::from_millis(300));
    }
}

fn main() {
    let args: Vec<String> = env::args().collect();

    match args.get(1).map(String::as_str) {
        Some("switch") => {
            let s: i32 = args.get(2).and_then(|v| v.parse().ok()).unwrap_or_else(|| {
                eprintln!("usage: hypr-ws switch <step>");
                exit(1)
            });
            cmd_switch(s);
        }
        Some("scroll") => {
            let d = args.get(2).map(String::as_str).unwrap_or_else(|| {
                eprintln!("usage: hypr-ws scroll <next|prev>");
                exit(1)
            });
            cmd_scroll(d);
        }
        Some("monitor") => {
            if args.len() < 5 {
                eprintln!("usage: hypr-ws monitor <dispatch> <num|rel> <value>");
                exit(1);
            }
            let v: i32 = args[4].parse().unwrap_or_else(|_| {
                eprintln!("value must be an integer");
                exit(1)
            });
            cmd_monitor(&args[2], &args[3], v);
        }
        Some("select") => {
            let ws: i32 = args.get(2).and_then(|v| v.parse().ok()).unwrap_or_else(|| {
                eprintln!("usage: hypr-ws select <workspace>");
                exit(1)
            });
            cmd_select(ws);
        }
        Some("watch") => {
            cmd_watch();
        }
        _ => {
            eprintln!("usage: hypr-ws <switch|scroll|monitor|select|watch> [args...]");
            exit(1);
        }
    }
}
