use serde::{Deserialize, Serialize};
use std::{
    env, fs,
    path::{Path, PathBuf},
    process::Command,
};

#[derive(Debug, Clone)]
struct KeyboardInfo {
    name: String,
    active_layout: u32,
    main: bool,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct LayoutState {
    depth: u32,
    keyboard: Option<String>,
    previous_layout: Option<u32>,
}

#[derive(Default)]
struct KeyboardBlock {
    name: Option<String>,
    active_layout: Option<u32>,
    main: bool,
}

fn state_path() -> PathBuf {
    if let Ok(path) = env::var("HYPR_SEARCH_LAYOUT_STATE_FILE") {
        return PathBuf::from(path);
    }

    if let Ok(path) = env::var("XDG_STATE_HOME") {
        return PathBuf::from(path).join("hypr/search-layout.json");
    }

    let home = env::var("HOME").unwrap_or_else(|_| ".".into());
    PathBuf::from(home).join(".local/state/hypr/search-layout.json")
}

fn read_state(path: &Path) -> LayoutState {
    fs::read_to_string(path)
        .ok()
        .and_then(|content| serde_json::from_str(&content).ok())
        .unwrap_or_default()
}

fn write_state(path: &Path, state: &LayoutState) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .map_err(|err| format!("failed to create {}: {err}", parent.display()))?;
    }

    let content = serde_json::to_string_pretty(state)
        .map_err(|err| format!("failed to encode state: {err}"))?;

    fs::write(path, content).map_err(|err| format!("failed to write {}: {err}", path.display()))
}

fn hyprctl_output(args: &[&str]) -> Result<String, String> {
    let output = Command::new("hyprctl")
        .args(args)
        .output()
        .map_err(|err| format!("failed to run hyprctl {}: {err}", args.join(" ")))?;

    if output.status.success() {
        return Ok(String::from_utf8_lossy(&output.stdout).into_owned());
    }

    let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
    if stderr.is_empty() {
        Err(format!("hyprctl {} failed", args.join(" ")))
    } else {
        Err(stderr)
    }
}

fn parse_keyboards(devices_text: &str) -> Vec<KeyboardInfo> {
    fn push_block(keyboards: &mut Vec<KeyboardInfo>, block: &KeyboardBlock) {
        if let (Some(name), Some(active_layout)) = (&block.name, block.active_layout) {
            keyboards.push(KeyboardInfo {
                name: name.clone(),
                active_layout,
                main: block.main,
            });
        }
    }

    let mut keyboards = Vec::new();
    let mut in_keyboards = false;
    let mut current = KeyboardBlock::default();
    let mut has_current = false;

    for line in devices_text.lines() {
        let trimmed = line.trim();

        if trimmed == "Keyboards:" {
            in_keyboards = true;
            continue;
        }

        if !in_keyboards {
            continue;
        }

        if matches!(trimmed, "Tablets:" | "Touch:" | "Switches:") {
            break;
        }

        if trimmed.starts_with("Keyboard at ") {
            if has_current {
                push_block(&mut keyboards, &current);
            }
            current = KeyboardBlock::default();
            has_current = true;
            continue;
        }

        if !has_current || trimmed.is_empty() {
            continue;
        }

        if current.name.is_none() && !trimmed.contains(':') {
            current.name = Some(trimmed.to_string());
            continue;
        }

        if let Some(value) = trimmed.strip_prefix("active layout index: ") {
            current.active_layout = value.parse::<u32>().ok();
            continue;
        }

        if let Some(value) = trimmed.strip_prefix("main: ") {
            current.main = value == "yes";
        }
    }

    if has_current {
        push_block(&mut keyboards, &current);
    }

    keyboards
}

fn detect_main_keyboard() -> Result<KeyboardInfo, String> {
    let devices = hyprctl_output(&["devices"])?;
    let keyboards = parse_keyboards(&devices);

    keyboards
        .iter()
        .find(|keyboard| keyboard.main)
        .cloned()
        .or_else(|| keyboards.into_iter().next())
        .ok_or_else(|| "hypr-search-layout: no keyboards found".to_string())
}

fn switch_layout(keyboard: &str, layout: u32) -> Result<(), String> {
    hyprctl_output(&["switchxkblayout", keyboard, &layout.to_string()]).map(|_| ())
}

fn enter_layout_lock() -> Result<(), String> {
    let path = state_path();
    let mut state = read_state(&path);

    if state.depth == 0 {
        let keyboard = detect_main_keyboard()?;
        state.keyboard = Some(keyboard.name.clone());
        state.previous_layout = Some(keyboard.active_layout);

        if keyboard.active_layout != 0 {
            switch_layout(&keyboard.name, 0)?;
        }
    }

    state.depth = state.depth.saturating_add(1);
    write_state(&path, &state)
}

fn exit_layout_lock() -> Result<(), String> {
    let path = state_path();
    let mut state = read_state(&path);

    if state.depth == 0 {
        return Ok(());
    }

    state.depth -= 1;

    if state.depth == 0 {
        let restore_layout = state.previous_layout.unwrap_or(0);
        if restore_layout != 0 {
            let keyboard_name = state
                .keyboard
                .clone()
                .or_else(|| detect_main_keyboard().ok().map(|keyboard| keyboard.name));

            if let Some(keyboard_name) = keyboard_name {
                let _ = switch_layout(&keyboard_name, restore_layout);
            }
        }

        state.keyboard = None;
        state.previous_layout = None;
    }

    write_state(&path, &state)
}

fn print_status() -> Result<(), String> {
    let path = state_path();
    let state = read_state(&path);
    let keyboard = detect_main_keyboard().ok();

    println!(
        "{}",
        serde_json::json!({
            "depth": state.depth,
            "keyboard": state.keyboard,
            "previous_layout": state.previous_layout,
            "current_main_keyboard": keyboard.as_ref().map(|it| &it.name),
            "current_main_layout": keyboard.map(|it| it.active_layout),
        })
    );

    Ok(())
}

fn usage() -> ! {
    eprintln!("usage: hypr-search-layout <enter|exit|status>");
    std::process::exit(1);
}

fn main() {
    let args: Vec<String> = env::args().collect();
    let result = match args.get(1).map(|arg| arg.as_str()) {
        Some("enter") => enter_layout_lock(),
        Some("exit") => exit_layout_lock(),
        Some("status") => print_status(),
        _ => usage(),
    };

    if let Err(err) = result {
        eprintln!("{err}");
        std::process::exit(1);
    }
}
