//! `pullman-lane`: runs a command in a lane of a machine pool, as `pullman lane` runs it.

use std::env;
use std::process;

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    process::exit(pullman_host::lane_main(&args));
}
