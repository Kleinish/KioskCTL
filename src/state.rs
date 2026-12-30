use crate::{input::Host, plugin::PluginRegistry};
use serde_json::Value;
use std::{path::PathBuf, sync::Arc, time::Instant};
use tokio::sync::RwLock;

pub struct AppState {
    pub config: RwLock<Value>,
    pub config_path: PathBuf,
    pub started: Instant,
    pub plugins: PluginRegistry,
    /// Where input devices are read and the input rule file is written.
    pub input_host: Host,
}
impl AppState {
    pub fn new(config: Value, path: PathBuf, input_host: Host) -> Arc<Self> {
        Arc::new(Self {
            config: RwLock::new(config),
            config_path: path,
            started: Instant::now(),
            plugins: PluginRegistry::default(),
            input_host,
        })
    }
}
