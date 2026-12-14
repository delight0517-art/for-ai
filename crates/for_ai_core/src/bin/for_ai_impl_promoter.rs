use std::env;
use std::fs;
use std::io::{self, Read};
use std::path::PathBuf;

use for_ai_core::impl_promoter::evaluate_promotion;

fn main() {
    let args: Vec<String> = env::args().collect();
    let mut project = String::from("for_ai");
    let mut repo_root: Option<PathBuf> = None;
    let mut session_file: Option<PathBuf> = None;
    let mut max_paths: usize = 5;

    let mut i = 1;
    while i < args.len() {
        match args[i].as_str() {
            "--project" if i + 1 < args.len() => {
                project = args[i + 1].clone();
                i += 2;
            }
            "--repo-root" if i + 1 < args.len() => {
                repo_root = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--session-file" if i + 1 < args.len() => {
                session_file = Some(PathBuf::from(&args[i + 1]));
                i += 2;
            }
            "--max-paths" if i + 1 < args.len() => {
                if let Ok(n) = args[i + 1].parse::<usize>() {
                    max_paths = n;
                }
                i += 2;
            }
            _ => {
                i += 1;
            }
        }
    }

    let Some(root) = repo_root else {
        eprintln!("Usage: for_ai_impl_promoter --project <id> --repo-root <dir> [--session-file <path>] [--max-paths 5]");
        std::process::exit(2);
    };

    let mut text = String::new();
    if let Some(sf) = session_file {
        if let Ok(content) = fs::read_to_string(&sf) {
            text.push_str(&content);
            text.push('\n');
        }
    } else {
        let _ = io::stdin().read_to_string(&mut text);
    }

    let plan = evaluate_promotion(&project, &root, &text, max_paths);
    println!("{}", plan.to_json());
}
