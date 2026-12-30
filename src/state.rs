use crate::{input::InputRoot, plugin::PluginRegistry};
use serde_json::Value;
use std::{collections::BTreeSet, path::PathBuf, sync::Arc, time::Instant};
use tokio::sync::{Mutex, RwLock};

pub struct AppState {
    pub config: RwLock<Value>,
    pub config_path: PathBuf,
    pub started: Instant,
    pub plugins: PluginRegistry,
    /// Where input devices are read and the input rule file is written.
    pub input_root: InputRoot,
    /// Held while the input rules are applied, so two requests never write
    /// the rule file at once. Holds the Cage processes that started before
    /// the current rule file ([`crate::input::Applied::stale_pids`]).
    pub input_stale: Mutex<BTreeSet<u32>>,
}
impl AppState {
    pub fn new(
        config: Value,
        path: PathBuf,
        input_root: InputRoot,
        input_stale: BTreeSet<u32>,
    ) -> Arc<Self> {
        Arc::new(Self {
            config: RwLock::new(config),
            config_path: path,
            started: Instant::now(),
            plugins: PluginRegistry::default(),
            input_root,
            input_stale: Mutex::new(input_stale),
        })
    }
}
