//! Controller of the software-factory plugin.
//!
//! A deterministic state machine drives every issue through plan, implementation, integration, local
//! acceptance, pull request, merge and sync, and starts the next one. Models do the work of a stage;
//! which stage runs, what counts as done and what is merged is decided here.
pub mod clock;
pub mod config;
pub mod engine;
pub mod prompts;
pub mod quota;
pub mod release;
pub mod scheduler;
pub mod service;
pub mod spec;
pub mod store;
pub mod testkit;
pub mod util;
pub mod vcs;
pub mod worker;
