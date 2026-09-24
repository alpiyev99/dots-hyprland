use serde::Deserialize;
use std::env;
use std::fs::{self, OpenOptions};
use std::io::{BufRead, BufReader, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::mpsc::{self, Receiver, Sender};
use std::thread;
use std::time::{Duration, Instant};

const PRIMARY: &str = "DP-1";
const SECONDARY: &str = "HDMI-A-1";
const PRIMARY_OFFSET: i32 = 0;
const SECONDARY_OFFSET: i32 = 100;
const RANGE_SIZE: i32 = 100;
const SELF_EVENT_GRACE_MS: u64 = 180;
const RESYNC_INTERVAL_MS: u64 = 1200;
const EVENT_PREFIXES: &[&str] = &[
    "workspacev2>>",
    "focusedmonv2>>",
    "createworkspacev2>>",
    "moveworkspacev2>>",
    "destroyworkspacev2>>",
];

#[derive(Deserialize, Clone)]
struct WsRef {
    id: i32,
}

#[derive(Deserialize, Clone)]
struct Monitor {
    name: String,
    focused: bool,
    #[serde(rename = "activeWorkspace")]
    active_workspace: WsRef,
}

#[derive(Clone, Copy)]
enum Mode {
    Num,
    Rel,
}

#[derive(Clone, Copy)]
enum CommandKind {
    Sync,
    Switch(Mode, i32),
    Move(Mode, i32),
}

struct ControlRequest {
    kind: CommandKind,
    reply: Sender<i32>,
}

enum Message {
    Control(ControlRequest),
    ResyncHint,
}

struct State {
    local: i32,
    last_apply: Instant,
}

fn parse_mode(s: &str) -> Option<Mode> {
    match s {
        "num" => Some(Mode::Num),
        "rel" => Some(Mode::Rel),
        _ => None,
    }
}

fn parse_command(parts: &[&str]) -> Option<CommandKind> {
    match parts.first().copied() {
        Some("sync") | Some("once") => Some(CommandKind::Sync),
        Some("switch") => {
            let mode = parse_mode(parts.get(1).copied()?)?;
            let value = parts.get(2)?.parse().ok()?;
            Some(CommandKind::Switch(mode, value))
        }
        Some("move") => {
            let mode = parse_mode(parts.get(1).copied()?)?;
            let value = parts.get(2)?.parse().ok()?;
            Some(CommandKind::Move(mode, value))
        }
        _ => None,
    }
}

fn run_output(args: &[&str]) -> Option<String> {
    let out = Command::new("hyprctl").args(args).output().ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).to_string())
}

fn hyprctl_json<T: serde::de::DeserializeOwned>(name: &str) -> Option<T> {
    let out = run_output(&["-j", name])?;
    serde_json::from_str(&out).ok()
}

fn hyprctl_dispatch(args: &[String]) {
    let _ = Command::new("hyprctl").arg("dispatch").args(args).output();
}

fn dispatch2(dispatcher: &str, arg: impl ToString) {
    hyprctl_dispatch(&[dispatcher.to_string(), arg.to_string()]);
}

fn get_monitors() -> Vec<Monitor> {
    hyprctl_json::<Vec<Monitor>>("monitors").unwrap_or_default()
}

fn local_index(ws_id: i32, offset: i32) -> Option<i32> {
    let start = offset + 1;
    let end = offset + RANGE_SIZE;
    if (start..=end).contains(&ws_id) {
        Some(ws_id - offset)
    } else {
        None
    }
}

fn wrap(local: i32, step: i32) -> i32 {
    ((local - 1 + step) % RANGE_SIZE + RANGE_SIZE) % RANGE_SIZE + 1
}

fn focused_monitor<'a>(monitors: &'a [Monitor]) -> Option<&'a Monitor> {
    monitors
        .iter()
        .find(|m| m.focused)
        .or_else(|| monitors.first())
}

fn choose_local(monitors: &[Monitor]) -> i32 {
    let mut ordered: Vec<&Monitor> = Vec::with_capacity(monitors.len());
    if let Some(focused) = focused_monitor(monitors) {
        ordered.push(focused);
    }
    for mon in monitors {
        if ordered.iter().any(|m| m.name == mon.name) {
            continue;
        }
        ordered.push(mon);
    }

    for mon in ordered {
        let local = match mon.name.as_str() {
            PRIMARY => local_index(mon.active_workspace.id, PRIMARY_OFFSET),
            SECONDARY => local_index(mon.active_workspace.id, SECONDARY_OFFSET),
            _ => None,
        };
        if let Some(local) = local {
            return local;
        }
    }

    1
}

fn apply_sync_local(local: i32, focused_name: &str) {
    let target_primary = PRIMARY_OFFSET + local;
    let target_secondary = SECONDARY_OFFSET + local;

    let order = if focused_name == SECONDARY {
        [(PRIMARY, target_primary), (SECONDARY, target_secondary)]
    } else {
        [(SECONDARY, target_secondary), (PRIMARY, target_primary)]
    };

    for (monitor, workspace) in order {
        dispatch2("focusmonitor", monitor);
        dispatch2("focusworkspaceoncurrentmonitor", workspace);
    }
}

fn reconcile_to_local(state: &mut State, local: i32) -> bool {
    let monitors = get_monitors();
    if monitors.len() < 2 {
        return false;
    }

    let primary = match monitors.iter().find(|m| m.name == PRIMARY) {
        Some(m) => m,
        None => return false,
    };
    let secondary = match monitors.iter().find(|m| m.name == SECONDARY) {
        Some(m) => m,
        None => return false,
    };

    let target_primary = PRIMARY_OFFSET + local;
    let target_secondary = SECONDARY_OFFSET + local;
    if primary.active_workspace.id == target_primary
        && secondary.active_workspace.id == target_secondary
    {
        state.local = local;
        return false;
    }

    let focused_name = focused_monitor(&monitors)
        .map(|m| m.name.as_str())
        .unwrap_or(PRIMARY)
        .to_string();
    apply_sync_local(local, &focused_name);
    state.local = local;
    state.last_apply = Instant::now();
    true
}

fn resync_from_world(state: &mut State, adopt_external: bool) -> bool {
    let monitors = get_monitors();
    if monitors.len() < 2 {
        return false;
    }

    if state.last_apply.elapsed() < Duration::from_millis(SELF_EVENT_GRACE_MS) {
        return false;
    }

    let wanted_local = if adopt_external {
        choose_local(&monitors)
    } else {
        state.local
    };
    reconcile_to_local(state, wanted_local)
}

fn switch_workspace_direct(mode: Mode, value: i32, state_local: Option<i32>) -> i32 {
    let monitors = get_monitors();
    if monitors.is_empty() {
        return 0;
    }
    let current_local = state_local.unwrap_or_else(|| choose_local(&monitors));
    let target_local = match mode {
        Mode::Num if (1..=RANGE_SIZE).contains(&value) => value,
        Mode::Rel => wrap(current_local, value),
        _ => return 1,
    };
    let focused_name = focused_monitor(&monitors)
        .map(|m| m.name.as_str())
        .unwrap_or(PRIMARY)
        .to_string();
    apply_sync_local(target_local, &focused_name);
    0
}

fn move_window_direct(mode: Mode, value: i32, state_local: Option<i32>) -> i32 {
    let monitors = get_monitors();
    let Some(focused) = focused_monitor(&monitors) else {
        return 0;
    };

    let base = match focused.name.as_str() {
        PRIMARY => PRIMARY_OFFSET,
        SECONDARY => SECONDARY_OFFSET,
        _ => return 1,
    };
    let current_local = local_index(focused.active_workspace.id, base)
        .or(state_local)
        .unwrap_or(1);
    let target_local = match mode {
        Mode::Num if (1..=RANGE_SIZE).contains(&value) => value,
        Mode::Rel => wrap(current_local, value),
        _ => return 1,
    };
    let target = base + target_local;
    dispatch2("movetoworkspacesilent", target);
    0
}

fn socket2_path() -> Option<PathBuf> {
    let his = env::var("HYPRLAND_INSTANCE_SIGNATURE").ok()?;
    let xdg = env::var("XDG_RUNTIME_DIR").ok()?;
    Some(
        PathBuf::from(xdg)
            .join("hypr")
            .join(his)
            .join(".socket2.sock"),
    )
}

fn runtime_dir() -> PathBuf {
    PathBuf::from(env::var("XDG_RUNTIME_DIR").unwrap_or_else(|_| "/tmp".into()))
        .join("hypr-workspace-sync")
}

fn control_socket_path() -> PathBuf {
    runtime_dir().join("control.sock")
}

fn acquire_lock() -> Option<std::fs::File> {
    let dir = runtime_dir();
    fs::create_dir_all(&dir).ok()?;
    let file = OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(dir.join("watch-rust.lock"))
        .ok()?;
    let rc = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) };
    if rc != 0 {
        return None;
    }
    Some(file)
}

fn cleanup_socket(path: &Path) {
    if path.exists() {
        let _ = fs::remove_file(path);
    }
}

fn spawn_control_listener(tx: Sender<Message>, socket_path: PathBuf) {
    thread::spawn(move || {
        if let Some(parent) = socket_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        cleanup_socket(&socket_path);
        let listener = match UnixListener::bind(&socket_path) {
            Ok(listener) => listener,
            Err(_) => return,
        };

        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { continue };
            let mut line = String::new();
            {
                let mut reader = BufReader::new(&mut stream);
                if reader.read_line(&mut line).is_err() {
                    continue;
                }
            }
            let Some(kind) = parse_command(&line.split_whitespace().collect::<Vec<_>>()) else {
                let _ = stream.write_all(b"1\n");
                continue;
            };
            let (reply_tx, reply_rx) = mpsc::channel();
            if tx
                .send(Message::Control(ControlRequest {
                    kind,
                    reply: reply_tx,
                }))
                .is_err()
            {
                let _ = stream.write_all(b"1\n");
                break;
            }
            let code = reply_rx.recv().unwrap_or(1);
            let _ = stream.write_all(format!("{code}\n").as_bytes());
        }

        cleanup_socket(&socket_path);
    });
}

fn spawn_resync_timer(tx: Sender<Message>) {
    thread::spawn(move || loop {
        thread::sleep(Duration::from_millis(RESYNC_INTERVAL_MS));
        if tx.send(Message::ResyncHint).is_err() {
            break;
        }
    });
}

fn spawn_event_watcher(tx: Sender<Message>) {
    thread::spawn(move || loop {
        let Some(path) = socket2_path() else {
            thread::sleep(Duration::from_secs(1));
            continue;
        };
        if !path.exists() {
            thread::sleep(Duration::from_secs(1));
            continue;
        }

        let stream = match UnixStream::connect(&path) {
            Ok(s) => s,
            Err(_) => {
                thread::sleep(Duration::from_millis(500));
                continue;
            }
        };

        let reader = BufReader::new(stream);
        for line in reader.lines() {
            let Ok(line) = line else { break };
            if !EVENT_PREFIXES.iter().any(|prefix| line.starts_with(prefix)) {
                continue;
            }
            if tx.send(Message::ResyncHint).is_err() {
                return;
            }
        }

        thread::sleep(Duration::from_millis(250));
    });
}

fn daemon_handle_control(state: &mut State, kind: CommandKind) -> i32 {
    match kind {
        CommandKind::Sync => {
            let _ = resync_from_world(state, true);
            0
        }
        CommandKind::Switch(mode, value) => {
            let target_local = match mode {
                Mode::Num if (1..=RANGE_SIZE).contains(&value) => value,
                Mode::Rel => wrap(state.local, value),
                _ => return 1,
            };
            let _ = reconcile_to_local(state, target_local);
            0
        }
        CommandKind::Move(mode, value) => move_window_direct(mode, value, Some(state.local)),
    }
}

fn daemon_loop(rx: Receiver<Message>) -> i32 {
    let mut state = State {
        local: choose_local(&get_monitors()),
        last_apply: Instant::now()
            .checked_sub(Duration::from_secs(1))
            .unwrap_or_else(Instant::now),
    };
    let _ = resync_from_world(&mut state, true);

    while let Ok(message) = rx.recv() {
        match message {
            Message::Control(req) => {
                let code = daemon_handle_control(&mut state, req.kind);
                let _ = req.reply.send(code);
            }
            Message::ResyncHint => {
                let _ = resync_from_world(&mut state, true);
            }
        }
    }
    0
}

fn daemon() -> i32 {
    let _lock = match acquire_lock() {
        Some(lock) => lock,
        None => return 0,
    };

    let (tx, rx) = mpsc::channel();
    let socket_path = control_socket_path();
    spawn_control_listener(tx.clone(), socket_path.clone());
    spawn_resync_timer(tx.clone());
    spawn_event_watcher(tx);
    let code = daemon_loop(rx);
    cleanup_socket(&socket_path);
    code
}

fn send_to_daemon(kind: CommandKind) -> Option<i32> {
    let command = match kind {
        CommandKind::Sync => "sync".to_string(),
        CommandKind::Switch(Mode::Num, value) => format!("switch num {value}"),
        CommandKind::Switch(Mode::Rel, value) => format!("switch rel {value}"),
        CommandKind::Move(Mode::Num, value) => format!("move num {value}"),
        CommandKind::Move(Mode::Rel, value) => format!("move rel {value}"),
    };

    let mut stream = UnixStream::connect(control_socket_path()).ok()?;
    stream.write_all(format!("{command}\n").as_bytes()).ok()?;
    let _ = stream.shutdown(std::net::Shutdown::Write);
    let mut buf = String::new();
    stream.read_to_string(&mut buf).ok()?;
    buf.trim().parse().ok()
}

fn parse_mode_value(args: &[String]) -> Option<(Mode, i32)> {
    let mode = parse_mode(args.get(2)?.as_str())?;
    let value = args.get(3)?.parse().ok()?;
    Some((mode, value))
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let code = match args.get(1).map(String::as_str) {
        None | Some("daemon") => daemon(),
        Some("sync") | Some("once") => send_to_daemon(CommandKind::Sync).unwrap_or_else(|| {
            let mut state = State {
                local: choose_local(&get_monitors()),
                last_apply: Instant::now()
                    .checked_sub(Duration::from_secs(1))
                    .unwrap_or_else(Instant::now),
            };
            let _ = resync_from_world(&mut state, true);
            0
        }),
        Some("switch") => match parse_mode_value(&args) {
            Some((mode, value)) => send_to_daemon(CommandKind::Switch(mode, value))
                .unwrap_or_else(|| switch_workspace_direct(mode, value, None)),
            None => 1,
        },
        Some("move") => match parse_mode_value(&args) {
            Some((mode, value)) => send_to_daemon(CommandKind::Move(mode, value))
                .unwrap_or_else(|| move_window_direct(mode, value, None)),
            None => 1,
        },
        _ => 1,
    };
    std::process::exit(code);
}
