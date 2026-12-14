use crate::ipc::json_escape;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MigrationStageSpec {
    pub stage: u8,
    pub phase: &'static str,
    pub title: &'static str,
    pub target: &'static str,
    pub description: &'static str,
    pub modules: &'static [&'static str],
    pub active: bool,
}

#[derive(Debug, Clone)]
pub struct IncrementalMigrationRoadmap {
    pub system_name: String,
    pub platform: String,
    pub daemon_port: u16,
    pub ipc_endpoint: String,
    pub big_bang_rewrite: bool,
    pub rollback_safe: bool,
    pub current_stage: u8,
    pub next_stage: Option<u8>,
    pub stages: Vec<MigrationStageSpec>,
}

impl IncrementalMigrationRoadmap {
    pub fn to_json(&self) -> String {
        let stages_json: Vec<String> = self
            .stages
            .iter()
            .map(|s| {
                let mods: Vec<String> = s
                    .modules
                    .iter()
                    .map(|m| format!("\"{}\"", json_escape(m)))
                    .collect();
                format!(
                    "{{\"stage\":{},\"phase\":\"{}\",\"title\":\"{}\",\"target\":\"{}\",\"description\":\"{}\",\"modules\":[{}],\"active\":{}}}",
                    s.stage,
                    json_escape(s.phase),
                    json_escape(s.title),
                    json_escape(s.target),
                    json_escape(s.description),
                    mods.join(","),
                    s.active
                )
            })
            .collect();

        let next_stage_json = match self.next_stage {
            Some(n) => n.to_string(),
            None => "null".to_string(),
        };

        format!(
            "{{\"system\":\"{}\",\"platform\":\"{}\",\"daemonPort\":{},\"ipcEndpoint\":\"{}\",\"bigBangRewrite\":{},\"rollbackSafe\":{},\"currentStage\":{},\"nextStage\":{},\"unixSocketSupported\":{},\"tcpNoDelay\":true,\"stages\":[{}]}}",
            json_escape(&self.system_name),
            json_escape(&self.platform),
            self.daemon_port,
            json_escape(&self.ipc_endpoint),
            self.big_bang_rewrite,
            self.rollback_safe,
            self.current_stage,
            next_stage_json,
            cfg!(unix),
            stages_json.join(",")
        )
    }
}

/// Builds the 3-stage incremental Rust migration diagnostic & roadmap
/// (1: Parsing/Compute FFI -> 2: Background Daemon -> 3: Cross-Platform Core)
/// without requiring a big-bang rewrite.
pub fn build_incremental_roadmap(
    system_name: &str,
    platform: &str,
    daemon_port: u16,
    has_ffi_core: bool,
    daemon_reachable: bool,
    has_ipc_core: bool,
) -> IncrementalMigrationRoadmap {
    let sys = if system_name.trim().is_empty() {
        "only_chat"
    } else {
        system_name.trim()
    };
    let plat = if platform.trim().is_empty() {
        if cfg!(target_os = "windows") {
            "windows"
        } else {
            "mac"
        }
    } else {
        platform.trim()
    };
    let is_aieb = matches!(
        sys.to_ascii_lowercase().as_str(),
        "aieb" | "mac_auto_router" | "account_router"
    );
    let port = if daemon_port == 0 {
        if is_aieb { 18880 } else { 8899 }
    } else {
        daemon_port
    };
    let ipc_endpoint = if is_aieb {
        format!("http://127.0.0.1:{port}/api/v1/account-chain")
    } else {
        format!("http://127.0.0.1:{port}/api/forai-feedback/ingest")
    };

    let stage1_active = has_ffi_core;
    let stage2_active = has_ffi_core && daemon_reachable;
    let stage3_active = has_ffi_core && has_ipc_core;

    let current_stage = if stage3_active && stage2_active {
        3
    } else if stage2_active {
        2
    } else if stage1_active {
        1
    } else {
        0
    };

    let next_stage = if !stage1_active {
        Some(1)
    } else if !stage2_active {
        Some(2)
    } else if !stage3_active {
        Some(3)
    } else {
        None
    };

    let stages = if is_aieb {
        vec![
            MigrationStageSpec {
                stage: 1,
                phase: "ffi_parse_compute",
                title: "aieb_account_chain_scoring",
                target: "rust_cdylib_napi_pyo3",
                description: "Move account-chain JSON parsing, quota/cooldown/auth_required filtering, and priority-ordered model resolution into safe Rust FFI while keeping existing Dart/Python router clients intact.",
                modules: &["aieb_route", "ipc", "parser"],
                active: stage1_active,
            },
            MigrationStageSpec {
                stage: 2,
                phase: "background_daemon",
                title: "aieb_router_daemon",
                target: "rust_daemon_binary",
                description: "Decouple account-chain health probing, quota refresh, and failover state persistence into a standalone Rust daemon on 127.0.0.1:18880 or Unix socket IPC.",
                modules: &["aieb_route", "ipc", "for_ai_auto_doctor"],
                active: stage2_active,
            },
            MigrationStageSpec {
                stage: 3,
                phase: "cross_platform_core",
                title: "cross_platform_aieb_core",
                target: "shared_rust_ipc_core",
                description: "Unify Mac/Windows aieb account-chain routing, IPC envelopes, and Dual-OS parity rules into a single cross-platform Rust core.",
                modules: &["aieb_route", "ipc", "migration", "lib"],
                active: stage3_active,
            },
        ]
    } else {
        vec![
            MigrationStageSpec {
                stage: 1,
                phase: "ffi_parse_compute",
                title: "large_json_log_parsing",
                target: "rust_cdylib_napi_pyo3",
                description: "Replace heavy JSON/log parsing, note diffing, deduplication, and 3-way merge with Rust cdylib FFI while keeping existing host UI/orchestration intact.",
                modules: &[
                    "parser",
                    "merge",
                    "dedup",
                    "detector",
                    "sanitizer",
                    "typing_guard",
                    "impl_promoter",
                ],
                active: stage1_active,
            },
            MigrationStageSpec {
                stage: 2,
                phase: "background_daemon",
                title: "standalone_background_daemon",
                target: "rust_daemon_binary",
                description: "Decouple long-running polling/sync/queue workers into a standalone Rust background daemon compatible with loopback HTTP (127.0.0.1:8899) or Unix socket IPC.",
                modules: &["for_ai_auto_doctor", "for_ai_impl_promoter", "ipc"],
                active: stage2_active,
            },
            MigrationStageSpec {
                stage: 3,
                phase: "cross_platform_core",
                title: "cross_platform_common_core",
                target: "shared_rust_ipc_core",
                description: "Unify Mac/Windows business logic, IPC envelopes, and Dual-OS parity rules into a single cross-platform Rust core.",
                modules: &["ipc", "migration", "lib"],
                active: stage3_active,
            },
        ]
    };

    IncrementalMigrationRoadmap {
        system_name: sys.to_string(),
        platform: plat.to_string(),
        daemon_port: port,
        ipc_endpoint,
        big_bang_rewrite: false,
        rollback_safe: true,
        current_stage,
        next_stage,
        stages,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roadmap_has_three_incremental_stages_and_no_big_bang() {
        let roadmap = build_incremental_roadmap("only_chat", "mac", 8899, true, false, true);
        assert!(!roadmap.big_bang_rewrite);
        assert!(roadmap.rollback_safe);
        assert_eq!(roadmap.stages.len(), 3);
        assert_eq!(roadmap.stages[0].phase, "ffi_parse_compute");
        assert_eq!(roadmap.stages[1].phase, "background_daemon");
        assert_eq!(roadmap.stages[2].phase, "cross_platform_core");
        assert_eq!(roadmap.current_stage, 1);
        assert_eq!(roadmap.next_stage, Some(2));
    }

    #[test]
    fn roadmap_reports_stage_3_when_all_capabilities_active() {
        let roadmap = build_incremental_roadmap("only_chat", "windows", 0, true, true, true);
        assert_eq!(roadmap.daemon_port, 8899);
        assert_eq!(roadmap.platform, "windows");
        assert_eq!(roadmap.current_stage, 3);
        assert_eq!(roadmap.next_stage, None);
        let json = roadmap.to_json();
        assert!(json.contains("\"bigBangRewrite\":false"));
        assert!(json.contains("\"rollbackSafe\":true"));
        assert!(json.contains("\"currentStage\":3"));
        assert!(json.contains("\"nextStage\":null"));
    }

    #[test]
    fn roadmap_supports_aieb_router_defaults_and_stage1_module() {
        let roadmap = build_incremental_roadmap("aieb", "mac", 0, true, false, true);
        assert_eq!(roadmap.system_name, "aieb");
        assert_eq!(roadmap.daemon_port, 18880);
        assert_eq!(roadmap.ipc_endpoint, "http://127.0.0.1:18880/api/v1/account-chain");
        assert_eq!(roadmap.stages[0].title, "aieb_account_chain_scoring");
        assert!(roadmap.stages[0].modules.contains(&"aieb_route"));
    }
}
