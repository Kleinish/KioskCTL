pub mod config;
pub mod doctor;
pub mod hardware;
pub mod input;
pub mod plugin;
pub mod state;
pub mod system;
pub mod tls;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
pub mod browser;
