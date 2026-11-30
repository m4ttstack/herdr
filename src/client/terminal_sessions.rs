use std::io::{self, BufRead, Write as _};
use std::sync::atomic::AtomicBool;

use base64::Engine;
use interprocess::local_socket::traits::Stream as _;
use interprocess::TryClone as _;
use tracing::info;

use crate::ipc::LocalStream;
use crate::protocol::{
    self, AttachScrollDirection, AttachScrollSource, ClientHostAppearance, ClientHostColor,
    ClientHostDefaultColorKind, ClientHostThemeUpdate, ClientMessage, ClientMouseButton,
    ClientMouseKind, ClientMousePosition, RenderEncoding, ServerMessage, MAX_GRAPHICS_FRAME_SIZE,
};
use crate::server::socket_paths::client_socket_path;

use super::{do_handshake, init_logging, write_to_server, ClientError, HandshakePixelCapabilities};

/// Runs a read-only terminal session observer and prints one JSON envelope per frame.
pub fn run_terminal_session_observe(target: String, cols: u16, rows: u16) -> io::Result<()> {
    let mut stream =
        connect_terminal_session_stream(target.clone(), cols, rows, "observing terminal session")?;
    write_to_server(&mut stream, &ClientMessage::ObserveTerminal { target })?;
    write_terminal_session_output(stream)
}

/// Runs a writable terminal session controller.
pub fn run_terminal_session_control(
    target: String,
    takeover: bool,
    cols: u16,
    rows: u16,
) -> io::Result<()> {
    let mut stream = connect_terminal_session_stream(
        target.clone(),
        cols,
        rows,
        "controlling terminal session",
    )?;
    write_to_server(
        &mut stream,
        &ClientMessage::ControlTerminal { target, takeover },
    )?;

    let mut write_stream = stream.try_clone()?;
    let _input_thread = std::thread::spawn(move || {
        let stdin = io::stdin();
        for line in stdin.lock().lines() {
            let Ok(line) = line else {
                break;
            };
            if line.trim().is_empty() {
                continue;
            }
            match terminal_control_messages_from_json(&line) {
                Ok(messages) => {
                    for message in messages {
                        let release = matches!(message, ClientMessage::Detach);
                        if write_to_server(&mut write_stream, &message).is_err() {
                            return;
                        }
                        if release {
                            return;
                        }
                    }
                }
                Err(err) => eprintln!("herdr: terminal session control input ignored: {err}"),
            }
        }
        let _ = write_to_server(&mut write_stream, &ClientMessage::Detach);
    });

    {
        let mut stdout = io::stdout().lock();
        serde_json::to_writer(&mut stdout, &terminal_session_capabilities_line())?;
        stdout.write_all(b"\n")?;
        stdout.flush()?;
    }
    write_terminal_session_output(stream)
}

/// The first record a control client prints: the optional commands this build
/// accepts, so a controller never sends one that would only be refused.
pub(super) fn terminal_session_capabilities_line() -> serde_json::Value {
    serde_json::json!({
        "type": "terminal.capabilities",
        "host_theme": true,
    })
}

fn connect_terminal_session_stream(
    target: String,
    cols: u16,
    rows: u16,
    log_message: &'static str,
) -> io::Result<LocalStream> {
    init_logging();

    let socket_path = client_socket_path();
    crate::logging::startup("client");
    info!(path = %socket_path.display(), target = %target, cols, rows, "{log_message}");

    let mut stream = match crate::ipc::connect_local_stream(&socket_path) {
        Ok(stream) => stream,
        Err(err) => {
            eprintln!("herdr: {}", ClientError::ConnectionFailed(err));
            std::process::exit(1);
        }
    };

    match do_handshake(
        &mut stream,
        cols,
        rows,
        0,
        0,
        HandshakePixelCapabilities {
            exact_geometry: false,
            sgr_mouse: false,
        },
        None,
        false,
        false,
        true,
        true,
        &AtomicBool::new(false),
    ) {
        Ok(handshake) if handshake.encoding == RenderEncoding::TerminalAnsi => {}
        Ok(handshake) => {
            eprintln!(
                "herdr: terminal session observe negotiated unsupported encoding {:?}",
                handshake.encoding
            );
            std::process::exit(1);
        }
        Err(err) => {
            eprintln!("herdr: {err}");
            std::process::exit(1);
        }
    }

    stream.set_nonblocking(false)?;
    Ok(stream)
}

fn write_terminal_session_output(mut stream: LocalStream) -> io::Result<()> {
    let mut stdout = io::stdout().lock();
    loop {
        match protocol::read_message(&mut stream, MAX_GRAPHICS_FRAME_SIZE) {
            Ok(ServerMessage::Terminal(frame)) => {
                let encoded = base64::engine::general_purpose::STANDARD.encode(&frame.bytes);
                let line = serde_json::json!({
                    "type": "terminal.frame",
                    "seq": frame.seq,
                    "encoding": "ansi",
                    "width": frame.width,
                    "height": frame.height,
                    "full": frame.full,
                    "bytes": encoded,
                });
                serde_json::to_writer(&mut stdout, &line)?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
            }
            Ok(ServerMessage::ServerShutdown { reason }) => {
                let line = serde_json::json!({
                    "type": "terminal.closed",
                    "reason": reason,
                });
                serde_json::to_writer(&mut stdout, &line)?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
                return Ok(());
            }
            Ok(ServerMessage::MouseCapture {
                enabled,
                sgr_pixels,
            }) => {
                let line = terminal_session_mouse_capture_line(enabled, sgr_pixels);
                serde_json::to_writer(&mut stdout, &line)?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
            }
            Ok(ServerMessage::Clipboard { data }) => {
                let line = terminal_session_clipboard_line(data);
                serde_json::to_writer(&mut stdout, &line)?;
                stdout.write_all(b"\n")?;
                stdout.flush()?;
            }
            Ok(ServerMessage::Graphics { .. }) => {}
            Ok(_) => {}
            Err(protocol::FramingError::UnexpectedEof) => return Ok(()),
            Err(err) => return Err(io::Error::other(err.to_string())),
        }
    }
}

#[derive(serde::Deserialize)]
#[serde(tag = "type")]
enum TerminalControlCommand {
    #[serde(rename = "terminal.input")]
    Input {
        text: Option<String>,
        bytes: Option<String>,
    },
    #[serde(rename = "terminal.resize")]
    Resize {
        cols: u16,
        rows: u16,
        #[serde(default)]
        cell_width_px: u32,
        #[serde(default)]
        cell_height_px: u32,
    },
    #[serde(rename = "terminal.scroll")]
    Scroll {
        direction: TerminalControlScrollDirection,
        lines: u16,
        #[serde(default)]
        source: TerminalControlScrollSource,
        #[serde(default)]
        column: Option<u16>,
        #[serde(default)]
        row: Option<u16>,
        #[serde(default)]
        modifiers: u8,
    },
    #[serde(rename = "terminal.mouse")]
    Mouse {
        #[serde(alias = "kind")]
        action: TerminalControlMouseAction,
        #[serde(default)]
        button: TerminalControlMouseButton,
        column: u16,
        row: u16,
        #[serde(default)]
        modifiers: u8,
        #[serde(default = "default_mouse_lines")]
        lines: u16,
    },
    #[serde(rename = "terminal.release")]
    Release {},
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum TerminalControlMouseAction {
    Down,
    Up,
    Drag,
    #[serde(alias = "moved")]
    Move,
    ScrollUp,
    ScrollDown,
    ScrollLeft,
    ScrollRight,
}

fn default_mouse_lines() -> u16 {
    1
}

/// The `terminal.mouse_capture` record a control client prints whenever the
/// server reports whether the attached pane wants mouse input.
pub(super) fn terminal_session_mouse_capture_line(
    enabled: bool,
    sgr_pixels: bool,
) -> serde_json::Value {
    serde_json::json!({
        "type": "terminal.mouse_capture",
        "enabled": enabled,
        "sgr_pixels": sgr_pixels,
    })
}

/// The `terminal.clipboard` record a control client prints when the attached
/// pane's program writes the clipboard with OSC 52. `bytes` stays base64, as
/// the server sent it.
pub(super) fn terminal_session_clipboard_line(data: String) -> serde_json::Value {
    serde_json::json!({
        "type": "terminal.clipboard",
        "bytes": data,
    })
}

#[derive(Clone, Copy, Default, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum TerminalControlMouseButton {
    #[default]
    Left,
    Right,
    Middle,
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum TerminalControlScrollDirection {
    Up,
    Down,
}

#[derive(Clone, Copy, Default, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum TerminalControlScrollSource {
    #[default]
    Wheel,
    PageKey,
}

#[derive(serde::Deserialize)]
struct TerminalControlType {
    #[serde(rename = "type")]
    kind: String,
}

#[derive(serde::Deserialize)]
struct TerminalControlHostTheme {
    #[serde(rename = "type")]
    _kind: String,
    #[serde(default)]
    fg: Option<String>,
    #[serde(default)]
    bg: Option<String>,
    #[serde(default)]
    appearance: Option<TerminalControlAppearance>,
    #[serde(default)]
    palette: Option<Vec<String>>,
}

#[derive(Clone, Copy, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
enum TerminalControlAppearance {
    Light,
    Dark,
}

fn parse_host_theme_color(field: &str, raw: &str) -> Result<ClientHostColor, String> {
    let hex = raw.strip_prefix('#').unwrap_or(raw);
    if hex.len() != 6 || !hex.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(format!(
            "terminal.host_theme {field} must be #rrggbb, not {raw:?}"
        ));
    }
    let channel = |at: usize| u8::from_str_radix(&hex[at..at + 2], 16).unwrap_or(0);
    Ok(ClientHostColor {
        r: channel(0),
        g: channel(2),
        b: channel(4),
    })
}

/// Parses one control line into the messages it stands for. `terminal.host_theme`
/// becomes one host theme update per field, the appearance first so the server
/// never infers it from the background in between.
pub(super) fn terminal_control_messages_from_json(raw: &str) -> Result<Vec<ClientMessage>, String> {
    let kind = serde_json::from_str::<TerminalControlType>(raw)
        .map_err(|err| format!("invalid json command: {err}"))?
        .kind;
    if kind != "terminal.host_theme" {
        return terminal_control_command_from_json(raw).map(|message| vec![message]);
    }
    let theme = serde_json::from_str::<TerminalControlHostTheme>(raw)
        .map_err(|err| format!("invalid terminal.host_theme: {err}"))?;
    let mut updates = Vec::new();
    if let Some(appearance) = theme.appearance {
        updates.push(ClientHostThemeUpdate::Appearance(match appearance {
            TerminalControlAppearance::Light => ClientHostAppearance::Light,
            TerminalControlAppearance::Dark => ClientHostAppearance::Dark,
        }));
    }
    if let Some(bg) = theme.bg.as_deref() {
        updates.push(ClientHostThemeUpdate::DefaultColor {
            kind: ClientHostDefaultColorKind::Background,
            color: parse_host_theme_color("bg", bg)?,
        });
    }
    if let Some(fg) = theme.fg.as_deref() {
        updates.push(ClientHostThemeUpdate::DefaultColor {
            kind: ClientHostDefaultColorKind::Foreground,
            color: parse_host_theme_color("fg", fg)?,
        });
    }
    if let Some(palette) = theme.palette {
        if palette.len() > 256 {
            return Err("terminal.host_theme palette holds at most 256 colors".into());
        }
        let colors = palette
            .iter()
            .enumerate()
            .map(|(index, color)| Ok((index as u8, parse_host_theme_color("palette", color)?)))
            .collect::<Result<Vec<_>, String>>()?;
        if !colors.is_empty() {
            updates.push(ClientHostThemeUpdate::PaletteColors(colors));
        }
    }
    if updates.is_empty() {
        return Err("terminal.host_theme needs fg, bg, appearance or palette".into());
    }
    Ok(updates
        .into_iter()
        .map(|update| ClientMessage::ClientShellHostTheme { update })
        .collect())
}

pub(super) fn terminal_control_command_from_json(raw: &str) -> Result<ClientMessage, String> {
    let command = serde_json::from_str::<TerminalControlCommand>(raw)
        .map_err(|err| format!("invalid json command: {err}"))?;
    match command {
        TerminalControlCommand::Input { text, bytes } => {
            let data = match (text, bytes) {
                (Some(_), Some(_)) => {
                    return Err("terminal.input accepts text or bytes, not both".into())
                }
                (Some(text), None) => text.into_bytes(),
                (None, Some(bytes)) => base64::engine::general_purpose::STANDARD
                    .decode(bytes)
                    .map_err(|err| format!("invalid terminal.input bytes: {err}"))?,
                (None, None) => Vec::new(),
            };
            Ok(ClientMessage::Input { data })
        }
        TerminalControlCommand::Resize {
            cols,
            rows,
            cell_width_px,
            cell_height_px,
        } => {
            if cols == 0 || rows == 0 {
                return Err("terminal.resize cols and rows must be greater than 0".into());
            }
            Ok(ClientMessage::Resize {
                cols,
                rows,
                cell_width_px,
                cell_height_px,
                pixel_mouse: false,
            })
        }
        TerminalControlCommand::Scroll {
            direction,
            lines,
            source,
            column,
            row,
            modifiers,
        } => {
            if lines == 0 {
                return Err("terminal.scroll lines must be greater than 0".into());
            }
            let direction = match direction {
                TerminalControlScrollDirection::Up => AttachScrollDirection::Up,
                TerminalControlScrollDirection::Down => AttachScrollDirection::Down,
            };
            let source = match source {
                TerminalControlScrollSource::Wheel => AttachScrollSource::Wheel,
                TerminalControlScrollSource::PageKey => AttachScrollSource::PageKey {
                    input: match direction {
                        AttachScrollDirection::Up => b"\x1b[5~".to_vec(),
                        AttachScrollDirection::Down => b"\x1b[6~".to_vec(),
                    },
                },
            };
            Ok(ClientMessage::AttachScroll {
                source,
                direction,
                lines,
                column,
                row,
                modifiers,
            })
        }
        TerminalControlCommand::Mouse {
            action,
            button,
            column,
            row,
            modifiers,
            lines,
        } => {
            if lines == 0 {
                return Err("terminal.mouse lines must be greater than 0".into());
            }
            let button = match button {
                TerminalControlMouseButton::Left => ClientMouseButton::Left,
                TerminalControlMouseButton::Right => ClientMouseButton::Right,
                TerminalControlMouseButton::Middle => ClientMouseButton::Middle,
            };
            let kind = match action {
                TerminalControlMouseAction::Down => ClientMouseKind::Down(button),
                TerminalControlMouseAction::Up => ClientMouseKind::Up(button),
                TerminalControlMouseAction::Drag => ClientMouseKind::Drag(button),
                TerminalControlMouseAction::Move => ClientMouseKind::Moved,
                TerminalControlMouseAction::ScrollUp => ClientMouseKind::ScrollUp,
                TerminalControlMouseAction::ScrollDown => ClientMouseKind::ScrollDown,
                TerminalControlMouseAction::ScrollLeft => ClientMouseKind::ScrollLeft,
                TerminalControlMouseAction::ScrollRight => ClientMouseKind::ScrollRight,
            };
            // The server encodes the event for the pane's mouse mode and drops it
            // when the application has not enabled mouse reporting.
            Ok(ClientMessage::AttachMouse {
                kind,
                position: ClientMousePosition::Cell { column, row },
                geometry: None,
                modifiers,
                lines,
            })
        }
        TerminalControlCommand::Release {} => Ok(ClientMessage::Detach),
    }
}
