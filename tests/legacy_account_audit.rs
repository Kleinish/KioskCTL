//! Audit: live code and docs must not refer to the Legacy Account (#31).
//!
//! The Legacy Account is the retired `kioskctl` system user and group. Only
//! migration and conflict-handling code may name it. Application names that
//! merely start with `kioskctl` (the binary, `kioskctl-agent`,
//! `kioskctl-browser`, `/etc/kioskctl`, `/var/lib/kioskctl`, `/run/kioskctl`)
//! are not account references and are never flagged.
//!
//! `docs/archive/` and `CHANGELOG.md` are history and are not audited.
use std::fs;
use std::path::{Path, PathBuf};

/// Files that are migration or conflict handling as a whole.
const ALLOWED_FILES: &[(&str, &str)] = &[
    (
        "install.sh",
        "detects the Legacy Account, rejects conflicts and migrates it",
    ),
    (
        "tests/test_install_harness.sh",
        "migration and conflict scenarios for install.sh",
    ),
    (
        "tests/legacy_account_audit.rs",
        "this audit's own sample lines",
    ),
];

/// Markdown sections (file, heading text) that describe the migration.
const ALLOWED_SECTIONS: &[(&str, &str)] = &[
    ("docs/INSTALLATION.md", "Migrating from the Legacy Account"),
    ("GLOSSARY.md", "Accounts and installation"),
];

/// History, not live code or docs.
const SKIPPED: &[&str] = &["docs/archive", "CHANGELOG.md", "target", ".git"];

const NAME: &str = "kioskctl";

fn is_name_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}

/// Byte offsets of every `kioskctl` that is a whole word, not part of a path
/// (`/usr/local/bin/kioskctl`, `/etc/kioskctl`) or a longer name
/// (`kioskctl-agent`, `kioskctl_token`, `KIOSKCTL_CONFIG`).
fn standalone(line: &str) -> Vec<usize> {
    let mut found = Vec::new();
    let mut from = 0;
    while let Some(pos) = line[from..].find(NAME) {
        let start = from + pos;
        let end = start + NAME.len();
        from = end;
        let before = line[..start].chars().next_back();
        let after = line[end..].chars().next();
        if before.is_some_and(|c| is_name_char(c) || c == '.') {
            continue;
        }
        if before == Some('/') && !line[..start].ends_with("/home/") {
            continue;
        }
        if after.is_some_and(|c| is_name_char(c) || c == '/') {
            continue;
        }
        if after == Some('.') && line[end + 1..].chars().next().is_some_and(is_name_char) {
            continue;
        }
        found.push(start);
    }
    found
}

fn word_before(line: &str, start: usize) -> String {
    line[..start]
        .trim_end_matches(['\'', '"', '`', ' ', '\t'])
        .rsplit([' ', '\t', '(', '['])
        .next()
        .unwrap_or("")
        .trim_matches(['\'', '"', '`'])
        .to_ascii_lowercase()
}

fn word_after(line: &str, end: usize) -> String {
    line[end..]
        .trim_start_matches(['\'', '"', '`', ' ', '\t'])
        .split(|c: char| !c.is_ascii_alphabetic())
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
}

/// True when the line names `kioskctl` as a system account.
fn names_legacy_account(line: &str) -> bool {
    const ACCOUNT_TOOLS: &[&str] = &[
        "useradd", "userdel", "usermod", "groupadd", "groupdel", "groupmod", "chown",
    ];
    const BEFORE: &[&str] = &[
        "--autologin",
        "-u",
        "id",
        "passwd",
        "user",
        "group",
        "account",
        "user=",
        "group=",
        "legacy",
    ];
    const AFTER: &[&str] = &[
        "account", "accounts", "user", "users", "group", "groups", "system", "home",
    ];
    let hits = standalone(line);
    if hits.is_empty() {
        return false;
    }
    let words: Vec<&str> = line
        .split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
        .collect();
    if ACCOUNT_TOOLS.iter().any(|t| words.contains(t)) {
        return true;
    }
    hits.into_iter().any(|start| {
        let end = start + NAME.len();
        let before = word_before(line, start);
        let glued = line[..start].rsplit([' ', '\t']).next().unwrap_or("");
        line[..start].ends_with("/home/")
            || line[..start].ends_with("kioskctl:")
            || line[end..].starts_with(":kioskctl")
            || line[end..].starts_with(":x:")
            || line[..start]
                .trim_end_matches(['\'', '"', ' ', '\t', ':', '='])
                .ends_with("kiosk_user")
            || BEFORE.contains(&before.as_str())
            || BEFORE.contains(&glued.to_ascii_lowercase().trim_matches(['\'', '"']))
            || AFTER.contains(&word_after(line, end).as_str())
    })
}

fn repo_files(root: &Path, dir: &Path, out: &mut Vec<PathBuf>) {
    let mut entries: Vec<_> = fs::read_dir(dir).unwrap().flatten().collect();
    entries.sort_by_key(|e| e.path());
    for entry in entries {
        let path = entry.path();
        let rel = path
            .strip_prefix(root)
            .unwrap()
            .to_string_lossy()
            .into_owned();
        if SKIPPED.iter().any(|s| rel == *s) {
            continue;
        }
        if path.is_dir() {
            repo_files(root, &path, out);
        } else {
            out.push(path);
        }
    }
}

/// Every Legacy Account reference outside the allowed files and sections, as
/// `path:line: text`.
fn violations(root: &Path) -> Vec<String> {
    let mut files = Vec::new();
    repo_files(root, root, &mut files);
    let mut found = Vec::new();
    for path in files {
        let rel = path
            .strip_prefix(root)
            .unwrap()
            .to_string_lossy()
            .into_owned();
        if ALLOWED_FILES.iter().any(|(f, _)| *f == rel) {
            continue;
        }
        let Ok(text) = fs::read_to_string(&path) else {
            continue; // binary file
        };
        let mut heading = String::new();
        for (n, line) in text.lines().enumerate() {
            if rel.ends_with(".md") && line.starts_with('#') {
                heading = line.trim_start_matches('#').trim().to_owned();
            }
            let allowed = ALLOWED_SECTIONS
                .iter()
                .any(|(f, h)| *f == rel && *h == heading);
            if !allowed && names_legacy_account(line) {
                found.push(format!("{rel}:{}: {}", n + 1, line.trim()));
            }
        }
    }
    found
}

#[test]
fn live_code_and_docs_do_not_name_the_legacy_account() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    let found = violations(root);
    assert!(
        found.is_empty(),
        "Legacy Account (`kioskctl` as an account) referenced outside migration handling:\n{}",
        found.join("\n")
    );
}

#[test]
fn allowed_files_and_sections_exist() {
    // A renamed file or heading would silently widen or break the allowlist.
    let root = Path::new(env!("CARGO_MANIFEST_DIR"));
    for (file, _) in ALLOWED_FILES {
        assert!(
            root.join(file).is_file(),
            "allowlisted file missing: {file}"
        );
    }
    for (file, heading) in ALLOWED_SECTIONS {
        let text = fs::read_to_string(root.join(file)).unwrap();
        assert!(
            text.lines()
                .any(|l| l.starts_with('#') && l.trim_start_matches('#').trim() == *heading),
            "allowlisted section missing: {file} # {heading}"
        );
    }
}

#[test]
fn flags_account_references() {
    for line in [
        "ExecStart=-/sbin/agetty --autologin kioskctl --noclear %I $TERM",
        "User=kioskctl",
        "Group=kioskctl",
        "chown -R kioskctl:kioskctl /var/lib/kioskctl",
        "runuser -u kioskctl -- wpctl status",
        "sudo -u kioskctl true",
        "id kioskctl",
        "getent passwd kioskctl",
        "useradd --system kioskctl",
        "usermod -aG video kioskctl",
        "The `kioskctl` system user owns the session.",
        "the 'kioskctl' account exists",
        "renaming the user 'kioskctl' to 'kiosk' failed.",
        "a kioskctl group",
        "kioskctl:x:716:825::/var/lib/kioskctl:/usr/sbin/nologin",
        "cd /home/kioskctl",
        "  kiosk_user: kioskctl",
        r#"{"kiosk_user":"kioskctl"}"#,
        "Found the legacy kioskctl install",
    ] {
        assert!(names_legacy_account(line), "not flagged: {line}");
    }
}

#[test]
fn ignores_application_names_and_paths() {
    for line in [
        "ExecStart=/usr/local/bin/kioskctl --config /etc/kioskctl/config.yaml serve",
        "systemctl restart kioskctl-agent.service kioskctl-browser.service",
        "ReadWritePaths=/etc/kioskctl /var/lib/kioskctl /run/kioskctl",
        "chown kiosk:kiosk /run/kioskctl-user",
        "chown root:root /usr/local/bin/kioskctl",
        "sudo kioskctl doctor --json",
        "runuser -u kiosk -- /usr/local/bin/kioskctl browser-session",
        "# kioskctl 0.6.0",
        "`kioskctl` turns a Linux machine into a remotely managed kiosk.",
        "The root `kioskctl` service that manages a Kiosk.",
        "let token = localStorage.getItem('kioskctl_token');",
        "export KIOSKCTL_CONFIG=/etc/kioskctl/config.yaml",
        "  base_topic: kioskctl",
        "name = \"kioskctl\"",
        "Copyright (c) 2026 kioskctl contributors",
        "the kiosk user runs Chromium",
        "use kioskctl::hardware;",
        "cd /var/lib && chown kiosk:kiosk kioskctl/chromium",
    ] {
        assert!(!names_legacy_account(line), "falsely flagged: {line}");
    }
}

#[test]
fn audit_reports_planted_reference_with_location() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("docs/archive")).unwrap();
    fs::write(dir.path().join("docs/archive/old.md"), "User=kioskctl\n").unwrap();
    fs::write(
        dir.path().join("CHANGELOG.md"),
        "- renamed the kioskctl user\n",
    )
    .unwrap();
    fs::write(dir.path().join("install.sh"), "id kioskctl\n").unwrap();
    fs::write(
        dir.path().join("GLOSSARY.md"),
        "### Accounts and installation\nThe retired `kioskctl` system user.\n### Other\nThe `kioskctl` user.\n",
    )
    .unwrap();
    fs::write(
        dir.path().join("unit.service"),
        "[Service]\nUser=kioskctl\n",
    )
    .unwrap();
    assert_eq!(
        violations(dir.path()),
        vec![
            "GLOSSARY.md:4: The `kioskctl` user.".to_owned(),
            "unit.service:2: User=kioskctl".to_owned(),
        ]
    );
}
