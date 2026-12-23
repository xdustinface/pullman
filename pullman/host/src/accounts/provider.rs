//! What every account provider answers, and the shapes it answers in, as `accounts/base.py`.
//!
//! A provider is one agent vendor. Each of its accounts has a folder of its own, holding that
//! account's login. The host hands the folder to the vendor's CLI and never reads, copies or
//! passes on the login in it.

use std::collections::HashMap;
use std::fs::{self, DirBuilder, Permissions};
use std::io::ErrorKind;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};

use serde::Serialize;

/// Variables a session gives the commands it runs. A CLI started with them would take itself
/// for part of that session.
const SESSION_ENV: [&str; 7] = [
    "CLAUDECODE",
    "CLAUDE_CODE_CHILD_SESSION",
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_MESSAGING_SOCKET",
    "CLAUDE_CODE_MESSAGING_TOKEN",
    "CLAUDE_CODE_SESSION_ID",
    "CLAUDE_CODE_SSE_PORT",
];

/// Variables that sign Claude in by themselves, or point it at another folder's login.
const CLAUDE_LOGIN_ENV: [&str; 17] = [
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_AUTH_TOKEN",
    "ANTHROPIC_FEDERATION_RULE_ID",
    "ANTHROPIC_IDENTITY_TOKEN",
    "ANTHROPIC_IDENTITY_TOKEN_FILE",
    "ANTHROPIC_PROFILE",
    "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR",
    "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
    "CLAUDE_CODE_USE_ANTHROPIC_AWS",
    "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_FOUNDRY",
    "CLAUDE_CODE_USE_MANTLE",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_SECURESTORAGE_CONFIG_DIR",
];
const CODEX_LOGIN_ENV: [&str; 7] = [
    "CODEX_ACCESS_TOKEN",
    "OPENAI_FEDERATION_RULE_ID",
    "OPENAI_IDENTITY_TOKEN_FILE",
    "OPENAI_IDENTITY_TOKEN_SOURCE",
    "OPENAI_SPIFFE_AUDIENCE",
    "OPENAI_SPIFFE_ID",
    "OPENAI_WORKLOAD_IDENTITY_CONTEXT",
];
/// Where Claude finds a profile that signs in a folder holding no login.
const ANTHROPIC_CONFIG_DIR: &str = "ANTHROPIC_CONFIG_DIR";

/// The vendors the host knows, in the order the page lists them.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Provider {
    Claude,
    Codex,
    Antigravity,
}

pub(super) const PROVIDERS: [Provider; 3] =
    [Provider::Claude, Provider::Codex, Provider::Antigravity];

impl Provider {
    pub(super) fn command(self) -> &'static str {
        if self == Self::Antigravity {
            "agy"
        } else {
            self.id()
        }
    }

    pub(super) fn id(self) -> &'static str {
        match self {
            Self::Claude => "claude",
            Self::Codex => "codex",
            Self::Antigravity => "antigravity",
        }
    }

    pub(super) fn label(self) -> &'static str {
        match self {
            Self::Claude => "Claude",
            Self::Codex => "Codex",
            Self::Antigravity => "Google Antigravity",
        }
    }

    /// The plan of an account that pays by API usage and so has no limits. Empty when the vendor
    /// offers none.
    pub(super) fn api_plan(self) -> &'static str {
        match self {
            Self::Claude => "API billing",
            Self::Codex => "API key",
            Self::Antigravity => "",
        }
    }

    /// Whether such an account signs in with an API key, which the operator pastes.
    pub(super) fn takes_key(self) -> bool {
        self == Self::Codex
    }

    pub(super) fn of(id: &str) -> Option<Self> {
        PROVIDERS.into_iter().find(|p| p.id() == id)
    }

    /// The words after the CLI's own that sign its folder out.
    pub(super) fn sign_out_words(self) -> &'static [&'static str] {
        match self {
            Self::Claude => &["auth", "logout"],
            Self::Codex => &["logout"],
            Self::Antigravity => &[],
        }
    }

    /// The variable that points the CLI at an account's folder.
    pub(super) fn home_env(self) -> &'static str {
        match self {
            Self::Claude => "CLAUDE_CONFIG_DIR",
            Self::Codex => "CODEX_HOME",
            Self::Antigravity => "PULLMAN_ANTIGRAVITY_ACCOUNT",
        }
    }

    fn login_env(self) -> &'static [&'static str] {
        match self {
            Self::Claude => &CLAUDE_LOGIN_ENV,
            Self::Codex => &CODEX_LOGIN_ENV,
            Self::Antigravity => &[
                "GEMINI_API_KEY",
                "GOOGLE_API_KEY",
                "GOOGLE_GEMINI_BASE_URL",
                "AGY_ADC_AUTH",
                "GOOGLE_APPLICATION_CREDENTIALS",
                "GOOGLE_GENAI_USE_VERTEXAI",
            ],
        }
    }
}

/// Who an account folder is signed in as. Everything else is empty when it is not.
#[derive(Debug, Default, PartialEq)]
pub(super) struct Login {
    pub(super) signed_in: bool,
    /// Or what the vendor shows of the API key the folder is signed in with.
    pub(super) email: String,
    /// Tells two accounts apart. One email can belong to several organizations.
    pub(super) identity: String,
    /// Empty when the account has no paid plan.
    pub(super) plan: String,
    /// When the sign-in ends however much it is used, in epoch seconds.
    pub(super) expires_at: Option<f64>,
    /// When the subscription began, in epoch seconds. It bills again every month from then.
    pub(super) subscribed_at: Option<f64>,
}

/// One usage limit the provider reports.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub(super) struct Limit {
    pub(super) id: String,
    pub(super) label: String,
    pub(super) used_percentage: f64,
    pub(super) resets_at: Option<f64>,
    /// The model the limit holds for, or None for a limit on everything.
    pub(super) model: Option<String>,
}

/// An account's limits, read at `updated_at`.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub(super) struct Usage {
    pub(super) limits: Vec<Limit>,
    pub(super) updated_at: f64,
    /// Unused credits that reset a limit early, and when the first of them expires.
    pub(super) reset_credits: i64,
    pub(super) credits_expire_at: Option<f64>,
}

/// A limit as `(id, label, used, resets_at, model)`, for a test to compare.
#[cfg(test)]
pub(super) type LimitRow<'a> = (&'a str, &'a str, f64, Option<f64>, Option<&'a str>);

#[cfg(test)]
impl Usage {
    pub(super) fn rows(&self) -> Vec<LimitRow<'_>> {
        self.limits
            .iter()
            .map(|l| {
                (
                    l.id.as_str(),
                    l.label.as_str(),
                    l.used_percentage,
                    l.resets_at,
                    l.model.as_deref(),
                )
            })
            .collect()
    }
}

/// The machine as the CLIs see it: the host's own environment and the user's home folder.
pub(super) struct Machine {
    pub(super) env: HashMap<String, String>,
    pub(super) home: PathBuf,
}

impl Machine {
    /// Returns the folder an environment variable names, unless it is empty or inside an
    /// added account's folder: a host started from a session on one inherits that folder.
    fn not_ours(&self, name: &str, is_account_home: impl Fn(&Path) -> bool) -> Option<String> {
        self.env
            .get(name)
            .filter(|v| !v.is_empty() && !is_account_home(Path::new(v)))
            .cloned()
    }

    /// Returns the environment `provider`'s CLI runs in to use the account in `home`.
    pub(super) fn env(&self, provider: Provider, home: &Path) -> HashMap<String, String> {
        let mut picked: Vec<(&str, Option<String>)> = Vec::new();
        picked.extend(provider.login_env().iter().map(|name| (*name, None)));
        picked.push((provider.home_env(), Some(home.display().to_string())));
        if provider == Provider::Claude {
            picked.push((
                ANTHROPIC_CONFIG_DIR,
                Some(home.join("anthropic").display().to_string()),
            ));
        }
        let mut env: HashMap<String, String> = self
            .env
            .iter()
            .filter(|(k, _)| {
                !SESSION_ENV.contains(&k.as_str()) && !picked.iter().any(|(name, _)| name == k)
            })
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        env.extend(
            picked
                .into_iter()
                .filter_map(|(name, value)| Some((name.to_string(), value?))),
        );
        env
    }

    /// Returns the folder Codex's own login keeps its files in, as `agents.CODEX_HOME` does.
    pub(super) fn codex_folder(&self, is_account_home: impl Fn(&Path) -> bool) -> PathBuf {
        self.not_ours(Provider::Codex.home_env(), is_account_home)
            .map_or_else(|| self.home.join(".codex"), PathBuf::from)
    }

    /// Returns an empty private folder to run a CLI in, so no project's own settings apply,
    /// as `cache.cache_dir("neutral")` makes it. Refuses a shared temp root another user made.
    pub(super) fn neutral_dir(&self) -> Result<PathBuf, String> {
        let tmp = self
            .env
            .get("TMPDIR")
            .filter(|t| !t.is_empty())
            .map_or("/tmp", String::as_str);
        let uid = unsafe { libc::getuid() };
        let root = Path::new(tmp).join(format!("pullman-{uid}"));
        let _ = DirBuilder::new().mode(0o700).create(&root);
        let held = fs::symlink_metadata(&root).map_err(|e| format!("{}: {e}", root.display()))?;
        if !held.is_dir() || held.uid() != uid || held.mode() & 0o022 != 0 {
            return Err(format!(
                "{} is not a directory private to this user, so the host will not use it",
                root.display()
            ));
        }
        fs::set_permissions(&root, Permissions::from_mode(0o700))
            .map_err(|e| format!("{}: {e}", root.display()))?;
        let target = root.join("neutral");
        match DirBuilder::new().mode(0o700).create(&target) {
            Err(e) if e.kind() != ErrorKind::AlreadyExists => {
                Err(format!("{}: {e}", target.display()))
            }
            _ => Ok(target),
        }
    }
}
