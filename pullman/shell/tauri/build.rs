use tauri_build::{AppManifest, Attributes};

fn main() {
    // A host's pages call these from a remote origin, which Tauri allows only for commands
    // the app declares here.
    let commands =
        AppManifest::new().commands(&["pop_out", "prepare_repo", "show_repo", "popped_repos"]);
    tauri_build::try_build(Attributes::new().app_manifest(commands)).expect("the app's build");
}
