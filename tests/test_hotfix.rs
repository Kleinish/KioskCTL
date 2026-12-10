/// Integration tests for `scripts/kioskctl-session`.
///
/// These tests execute the session script with a stub `cage` executable
/// to verify the actual runtime behaviour that the previous source-text
/// assertions could not catch.

#[test]
fn test_session_clears_wayland_display() {
    let tmp = tempfile::tempdir().expect("create tempdir");
    let output = tmp.path().join("cage.log");

    // Build a stub cage that logs its environment and arguments.
    // Uses `>` for the args (first write) and `>>` for env (append).
    let stub = tmp.path().join("cage");
    let stub_content = format!(
        "#!/bin/sh\necho \"$@\" > \"{}\"\nenv >> \"{}\"\n",
        output.display(),
        output.display()
    );
    std::fs::write(&stub, stub_content).expect("write stub cage");
    std::process::Command::new("chmod")
        .arg("+x")
        .arg(&stub)
        .status()
        .expect("chmod stub cage");

    // Prepend stub dir to PATH so `command -v cage` finds it.
    let original_path = std::env::var("PATH").unwrap_or_default();
    let path = format!("{}:{}", tmp.path().display(), original_path);

    // Run the session script with WAYLAND_DISPLAY deliberately set.
    let script = "scripts/kioskctl-session";
    let status = std::process::Command::new("/bin/sh")
        .arg(script)
        .env("WAYLAND_DISPLAY", "stale-display")
        .env("PATH", path)
        .status()
        .expect("spawn session script");

    // The stub cage runs and then exits 0.
    assert!(status.success(), "stub cage should exit 0");

    // Parse the logged output.
    // Format: first block = command args (from `echo "$@" > file`),
    // second block = env output (from `env >> file`).
    let log = std::fs::read_to_string(&output).expect("read cage.log");
    let mut env_vars: std::collections::HashMap<&str, &str> = std::collections::HashMap::new();
    let mut args = String::new();

    for line in log.lines() {
        if line.is_empty() {
            continue;
        }
        if !args.is_empty() {
            // We've moved past the command line into env output.
            if let Some((key, val)) = line.split_once('=') {
                env_vars.insert(key, val);
            }
        } else {
            // First non-empty line is the command args.
            args.push_str(line);
        }
    }

    // Assert 1: WAYLAND_DISPLAY must be absent from Cage's environment.
    assert!(
        !env_vars.contains_key("WAYLAND_DISPLAY"),
        "Cage must NOT receive WAYLAND_DISPLAY; env keys: {env_vars:?}"
    );

    // Assert 2: the invocation uses the `--` separator.
    // $@ does NOT include the script name; args start with `-- `.
    assert!(
        args.starts_with("-- "),
        "Cage must be invoked with the portable pass-through separator (--); got: {args}"
    );

    // Assert 3: verify the kioskctl arguments after `--`.
    let expected = "-- /usr/local/bin/kioskctl";
    assert!(
        args.starts_with(expected),
        "Cage invocation must pass the full kioskctl path; got: {args}"
    );
}

#[test]
fn test_session_uses_portable_cage_flags() {
    // Same stub as above but a minimal assertion — just confirms the
    // `--` separator is present when the script invokes cage.
    let tmp = tempfile::tempdir().expect("create tempdir");
    let output = tmp.path().join("cage.log");

    let stub = tmp.path().join("cage");
    let stub_content = format!(
        "#!/bin/sh\necho \"$@\" > \"{}\"\nexit 0\n",
        output.display()
    );
    std::fs::write(&stub, stub_content).expect("write stub cage");
    std::process::Command::new("chmod")
        .arg("+x")
        .arg(&stub)
        .status()
        .expect("chmod stub cage");

    let original_path = std::env::var("PATH").unwrap_or_default();
    let path = format!("{}:{}", tmp.path().display(), original_path);

    let script = "scripts/kioskctl-session";
    let status = std::process::Command::new("/bin/sh")
        .arg(script)
        .env("PATH", path)
        .status()
        .expect("spawn session script");

    assert!(status.success(), "stub cage should exit 0");

    let log = std::fs::read_to_string(&output).expect("read cage.log");
    // $@ does NOT include the script name; args start with `-- `.
    assert!(
        log.starts_with("-- "),
        "Session script must invoke cage with portable pass-through flags (--); got: {log}"
    );
}
