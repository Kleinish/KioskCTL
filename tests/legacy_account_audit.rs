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
use std::path::Path;
use std::process::Command;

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
        "tests/tls-migration-fixtures/install-0.6.20.sh",
        "a byte-for-byte copy of the 0.6.20 install.sh, kept as a test fixture",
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

/// Commands whose arguments name accounts.
const ACCOUNT_TOOLS: &[&str] = &[
    "useradd", "userdel", "usermod", "groupadd", "groupdel", "groupmod", "chown", "chgrp",
];

/// Option or key names (dashes and a trailing `=` or `:` removed) that take an
/// account: `--autologin kioskctl`, `-u kioskctl`, `User=kioskctl`,
/// `kiosk_user: kioskctl`, `install -o kioskctl -g kioskctl`.
const ACCOUNT_OPTIONS: &[&str] = &[
    "autologin",
    "u",
    "iu",
    "user",
    "uid",
    "o",
    "owner",
    "g",
    "group",
    "gid",
    "supplementarygroups",
    "kiosk_user",
];

/// Words that, right before the name, make it an account: `id kioskctl`,
/// `getent passwd kioskctl`, "the user 'kioskctl'", "legacy kioskctl".
const WORDS_BEFORE_ACCOUNT: &[&str] = &["id", "passwd", "account", "legacy"];

/// Words that, right after the name, make it an account: "`kioskctl` user".
const WORDS_AFTER_ACCOUNT: &[&str] = &[
    "account", "accounts", "user", "users", "group", "groups", "system", "home",
];

/// Commands whose `-u` takes a unit, not a user.
const UNIT_TOOLS: &[&str] = &["journalctl", "systemctl"];

fn is_name_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '_' || c == '-'
}

fn words(text: &str) -> impl Iterator<Item = &str> {
    text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
}

/// Byte offsets of every `kioskctl` (any case) that is a whole word, not part
/// of a path (`/usr/local/bin/kioskctl`, `/etc/kioskctl`) or a longer name
/// (`kioskctl-agent`, `kioskctl_token`, `KIOSKCTL_CONFIG`).
fn whole_word_names(line: &str) -> Vec<usize> {
    let lower = line.to_ascii_lowercase(); // same byte offsets as `line`
    let mut found = Vec::new();
    let mut from = 0;
    while let Some(pos) = lower[from..].find(NAME) {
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

/// The token right before `start`, lowercased, without quotes, leading dashes
/// or a trailing `=`/`:`: `--user=` -> `user`, `"kiosk_user":"` -> `kiosk_user`.
fn option_before(line: &str, start: usize) -> String {
    let token = line[..start]
        .trim_end_matches(['\'', '"', '`', ' ', '\t'])
        .rsplit([' ', '\t', '(', '[', '{', ','])
        .next()
        .unwrap_or("");
    token
        .trim_matches(['\'', '"', '`'])
        .trim_start_matches('-')
        .trim_end_matches(['=', ':', '\'', '"'])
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

/// The shell command (between `;`, `&&`, `||` and `|`) that contains `at`.
fn command_around(line: &str, at: usize) -> &str {
    let begin = line[..at].rfind([';', '&', '|']).map_or(0, |i| i + 1);
    let end = line[at..]
        .find([';', '&', '|'])
        .map_or(line.len(), |i| at + i);
    &line[begin..end]
}

/// True when the line names `kioskctl` as a system account.
fn names_legacy_account(line: &str) -> bool {
    whole_word_names(line).into_iter().any(|start| {
        let end = start + NAME.len();
        let command = command_around(line, start);
        let option = option_before(line, start);
        let unit_option = option == "u" && words(command).any(|w| UNIT_TOOLS.contains(&w));
        words(command).any(|w| ACCOUNT_TOOLS.contains(&w))
            || line[..start].ends_with("/home/")
            || line[..start].to_ascii_lowercase().ends_with("kioskctl:")
            || line[end..].to_ascii_lowercase().starts_with(":kioskctl")
            || line[end..].starts_with(":x:")
            || (ACCOUNT_OPTIONS.contains(&option.as_str()) && !unit_option)
            || WORDS_BEFORE_ACCOUNT.contains(&option.as_str())
            || WORDS_AFTER_ACCOUNT.contains(&word_after(line, end).as_str())
    })
}

fn relative(root: &Path, path: &Path) -> String {
    path.strip_prefix(root)
        .unwrap()
        .to_string_lossy()
        .into_owned()
}

/// Tracked files when `root` is a git checkout (so untracked build output such
/// as `dist/` is ignored), otherwise every file under `root`.
fn repo_files(root: &Path) -> Vec<String> {
    let toplevel = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["rev-parse", "--show-toplevel"])
        .output();
    let is_checkout = toplevel.as_ref().is_ok_and(|o| {
        o.status.success()
            && fs::canonicalize(String::from_utf8_lossy(&o.stdout).trim()).ok()
                == fs::canonicalize(root).ok()
    });
    let mut files = Vec::new();
    if is_checkout {
        let out = Command::new("git")
            .arg("-C")
            .arg(root)
            .args(["ls-files", "-z"])
            .output()
            .expect("git ls-files");
        assert!(out.status.success(), "git ls-files failed");
        files.extend(
            String::from_utf8_lossy(&out.stdout)
                .split('\0')
                .filter(|f| !f.is_empty())
                .map(str::to_owned),
        );
    } else {
        walk(root, root, &mut files);
    }
    files.retain(|rel| {
        !SKIPPED
            .iter()
            .any(|s| rel == s || rel.starts_with(&format!("{s}/")))
    });
    files.sort();
    files
}

fn walk(root: &Path, dir: &Path, out: &mut Vec<String>) {
    for entry in fs::read_dir(dir).unwrap().flatten() {
        let path = entry.path();
        if entry.file_type().unwrap().is_dir() {
            walk(root, &path, out);
        } else {
            out.push(relative(root, &path));
        }
    }
}

/// Markdown heading level and text, ignoring `#` lines in code blocks.
fn heading(line: &str) -> Option<(usize, &str)> {
    let level = line.chars().take_while(|&c| c == '#').count();
    (level > 0 && line[level..].starts_with(' ')).then(|| (level, line[level..].trim()))
}

/// Every Legacy Account reference outside the allowed files and sections, as
/// `path:line: text`.
fn violations(root: &Path) -> Vec<String> {
    let mut found = Vec::new();
    for rel in repo_files(root) {
        if ALLOWED_FILES.iter().any(|(f, _)| *f == rel) {
            continue;
        }
        let Ok(text) = fs::read_to_string(root.join(&rel)) else {
            continue; // binary or deleted file
        };
        let markdown = rel.ends_with(".md");
        let mut in_code = false;
        // Level of the allowed section we are in; its subsections stay allowed.
        let mut allowed_level: Option<usize> = None;
        for (n, line) in text.lines().enumerate() {
            if markdown && line.trim_start().starts_with("```") {
                in_code = !in_code;
            }
            if let Some((level, title)) = heading(line).filter(|_| markdown && !in_code) {
                if allowed_level.is_none_or(|allowed| level <= allowed) {
                    allowed_level = ALLOWED_SECTIONS
                        .iter()
                        .any(|(f, h)| *f == rel && *h == title)
                        .then_some(level);
                }
            }
            if allowed_level.is_none() && names_legacy_account(line) {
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
    for (file, section) in ALLOWED_SECTIONS {
        let text = fs::read_to_string(root.join(file)).unwrap();
        assert!(
            text.lines()
                .any(|l| heading(l).is_some_and(|(_, title)| title == *section)),
            "allowlisted section missing: {file} # {section}"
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
        "sudo -iu kioskctl",
        "runuser --user kioskctl -- true",
        "runuser --user=kioskctl -- true",
        "systemd-run --uid=kioskctl true",
        "install -o kioskctl -m 0644 a b",
        "install -g kioskctl -m 0644 a b",
        "chgrp kioskctl /var/lib/kioskctl",
        "SupplementaryGroups=kioskctl",
        "Kioskctl user",
        "groupmod -n kiosk KIOSKCTL",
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
        "journalctl -u kioskctl -n 40",
        "chown root:root /usr/local/bin/x && kioskctl doctor",
        "sudo -u kiosk kioskctl doctor",
    ] {
        assert!(!names_legacy_account(line), "falsely flagged: {line}");
    }
}

#[test]
fn allowed_section_covers_subsections_and_ignores_code_comments() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("docs")).unwrap();
    fs::write(
        dir.path().join("docs/INSTALLATION.md"),
        "## Migrating from the Legacy Account\n\
         id kioskctl\n\
         ### Details\n\
         usermod -l kiosk kioskctl\n\
         ```bash\n\
         # not a heading\n\
         ```\n\
         getent passwd kioskctl\n\
         ## Activating\n\
         The `kioskctl` account.\n",
    )
    .unwrap();
    assert_eq!(
        violations(dir.path()),
        vec!["docs/INSTALLATION.md:10: The `kioskctl` account.".to_owned()]
    );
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
