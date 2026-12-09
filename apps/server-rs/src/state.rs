//! Shared server state.

use crate::domain::collab::Collab;
use crate::domain::preferences::PreferencesPatch;
use crate::domain::session::SessionManager;
use crate::ws::lsp::LspRegistry;

/// Enough that a burst of settings toggles never makes a live tab miss one;
/// a tab that still falls behind is told by the lag and re-reads.
const PREFERENCES_BACKLOG: usize = 32;

pub struct AppState {
    pub sessions: SessionManager,
    pub lsp_registry: LspRegistry,
    pub port: std::sync::atomic::AtomicU16,
    /// Fans a preferences change out to every open runtime socket, so a
    /// setting changed on one device lands on the others without a reload.
    pub preference_changes: tokio::sync::broadcast::Sender<PreferencesPatch>,
    /// Read once at startup: an empty value means no token is required.
    pub access_token: Option<String>,
    /// The origins and hosts the guards accept, read once at startup.
    pub origins: crate::util::OriginConfig,
    /// Who shares which persistent workspace, and what revision it is on.
    pub collab: Collab,
}

impl AppState {
    pub fn new(access_token: Option<String>) -> Self {
        AppState {
            sessions: SessionManager::new(),
            lsp_registry: LspRegistry::new(),
            port: std::sync::atomic::AtomicU16::new(0),
            preference_changes: tokio::sync::broadcast::channel(PREFERENCES_BACKLOG).0,
            access_token,
            origins: crate::util::OriginConfig::from_env(),
            collab: Collab::new(),
        }
    }
}
