Here’s a **complete, high-quality `claude.md` prompt** you can use to generate your terminal-based SSH manager project in **Zig**. I’ve structured it like a real engineering spec so Claude (or any LLM) produces serious, production-ready output instead of toy code.

---

# 📄 `claude.md` — SSH Manager (Terminal UI, Zig)

```md
# Project: Terminal-based SSH Session Manager (Zig)

## Overview
Build a high-performance, terminal-based SSH client manager written in Zig.  
The tool should allow users to manage multiple SSH sessions simultaneously, similar to tmux/htop-style interfaces, with built-in SFTP transfer capabilities between remote hosts.

The application must run on all Unix-like systems:
- Linux
- macOS
- Android (via Termux or similar)

---

## Core Goals

1. Multi-session SSH management (like tmux but SSH-aware)
2. Interactive Terminal UI (TUI)
3. File transfer via SFTP (including remote-to-remote)
4. Lightweight, fast, minimal dependencies (Zig-first philosophy)
5. Cross-platform Unix compatibility

---

## Key Features

### 1. SSH Session Manager
- Create, close, and switch between multiple SSH sessions
- Session tabs or panes (like tmux splits)
- Named sessions (e.g., `prod-server`, `db-node`)
- Persistent session config (save/load)

### 2. Terminal UI (TUI)
- Full-screen terminal interface (like htop or lazygit)
- Keyboard-driven navigation
- Pane splitting:
  - Vertical split
  - Horizontal split
- Session list sidebar
- Status bar (connection info, latency, active host)

### 3. SSH Connectivity
- Use standard SSH protocol (OpenSSH-compatible)
- Support:
  - Password authentication
  - Private key authentication
  - SSH agent forwarding
- Config file support (~/.ssh/config parsing)

### 4. SFTP File Manager
- Browse remote directories
- Upload/download files
- Copy files:
  - Local → Remote
  - Remote → Local
  - Remote → Remote (via proxy transfer or streaming)
- Two-pane file manager UI (like Midnight Commander)

### 5. Remote-to-Remote Transfer
- Allow selecting:
  - Source SSH session
  - Destination SSH session
- Transfer files directly without saving locally (streaming)

### 6. Command Execution
- Execute commands in active session
- Broadcast command to multiple sessions
- Capture output logs

### 7. Session Persistence
- Save session layouts
- Restore sessions on restart

---

## Technical Requirements

### Language
- Zig (latest stable)

### Architecture
- Modular design:
  - `ssh/` → SSH handling
  - `tui/` → UI rendering
  - `sftp/` → file transfer
  - `core/` → session manager
  - `config/` → config parsing

### Libraries / Dependencies
Prefer:
- Native Zig stdlib where possible
- Minimal external dependencies
- If required:
  - libssh or libssh2 (via Zig bindings)

---

## Terminal UI Design

### Layout
```

+--------------------------------------------------+
| Session Tabs                                     |
+----------------------+---------------------------+
| Session List         | Active Terminal Pane      |
| (left sidebar)       |                           |
|                      |                           |
+----------------------+---------------------------+
| Status Bar                                       |
+--------------------------------------------------+

```

### Keybindings (example)
- `Ctrl+n` → new session
- `Ctrl+w` → close session
- `Ctrl+h/j/k/l` → navigate panes
- `Ctrl+s` → split pane
- `Tab` → switch session
- `Ctrl+f` → open file manager
- `Ctrl+b` → broadcast mode

---

## SFTP UI

Two-pane layout:
```

| Local Files | Remote Files |
| ----------- | ------------ |
| file1.txt   | fileA.log    |
| file2.txt   | fileB.conf   |

```

Commands:
- `Enter` → open directory
- `u` → upload
- `d` → download
- `c` → copy between sessions

---

## Cross-Platform Requirements

Ensure compatibility with:
- Linux (glibc + musl)
- macOS
- Android (Termux)

Avoid:
- OS-specific syscalls unless abstracted
- Heavy dependencies

---

## Performance Goals

- Fast startup (<100ms)
- Low memory usage
- Handle 10+ SSH sessions smoothly

---

## Security Considerations

- Do not store plaintext passwords
- Use SSH key-based auth wherever possible
- Secure handling of credentials
- Optional encrypted config storage

---

## Deliverables

1. Full Zig project structure
2. Build instructions (zig build)
3. Working SSH connection module
4. Basic TUI framework
5. Multi-session support
6. SFTP file transfer implementation
7. Example config file

---

## Nice-to-Have Features (Optional)

- SSH tunneling / port forwarding
- Clipboard integration
- Mouse support
- Themes (colors)
- Plugin system

---

## Output Expectations

- Production-quality Zig code
- Clear module separation
- Comments explaining design decisions
- No pseudo-code — fully functional implementations

---

## Development Approach

1. Start with SSH connection module
2. Build minimal TUI renderer
3. Add session manager
4. Integrate SSH into UI
5. Add SFTP module
6. Implement file manager UI
7. Add remote-to-remote transfer
8. Optimize and polish UX

---

## Important Constraints

- Must be terminal-only (no GUI frameworks)
- Must feel like native Unix tools (htop, tmux, ranger)
- Must compile with Zig toolchain only
- Avoid unnecessary abstraction layers

---

## Inspiration

- tmux
- htop
- lazygit
- ranger
- midnight commander

---

## Final Goal

A powerful, developer-friendly SSH manager that replaces:
- basic ssh CLI
- separate SFTP tools
- tmux for SSH workflows

All inside one unified terminal interface.
```


