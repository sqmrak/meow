use std::process::Command;

#[test]
fn the_packaged_gui_answers_only_the_brighton_password_prompt() {
    let run = |prompt: &str| {
        Command::new(env!("CARGO_BIN_EXE_meow"))
            .env("MEOW_BRIGHTON_ASKPASS", "1")
            .arg(prompt)
            .output()
            .unwrap()
    };
    let correct = run("root@meow-brighton-ios6's password: ");
    assert!(correct.status.success());
    assert_eq!(correct.stdout, b"alpine\n");

    for prompt in ["root@another-host's password:", "Are you sure you want to continue connecting?"] {
        let rejected = run(prompt);
        assert_eq!(rejected.status.code(), Some(1));
        assert!(rejected.stdout.is_empty());
    }
}
