//! 連線引導的持久意圖；有效的 listener 及私鑰不由這份結構提供。
use serde::{Deserialize, Serialize};

pub const KEY: &str = "connection_guidance.v1";

#[derive(Clone, Debug, Default, Deserialize, Eq, PartialEq, Serialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct Settings {
    pub revision: u64,
    pub enabled: bool,
    pub interface_id: Option<String>,
    pub instance_name: Option<String>,
    pub port: Option<u16>,
    pub key_generation: Option<String>,
    pub service_host: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Patch {
    pub expected_revision: u64,
    pub nearby: NearbyPatch,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NearbyPatch {
    pub enabled: bool,
    pub interface_id: Option<String>,
    pub instance_name: Option<String>,
    #[serde(default)]
    pub rotate_key: bool,
    #[serde(default)]
    pub reselect_port: bool,
}

impl NearbyPatch {
    pub fn valid(&self) -> bool {
        (self.enabled || !(self.rotate_key || self.reselect_port))
            && self.interface_id.as_ref().is_none_or(|id| {
                !id.trim().is_empty() && id.len() <= 256 && !id.chars().any(char::is_control)
            })
            && self.instance_name.as_ref().is_none_or(|name| {
                !name.trim().is_empty()
                    && name.chars().count() <= 40
                    && name.len() <= 63
                    && !name.chars().any(char::is_control)
            })
    }

    pub fn apply(&self, old: &Settings) -> Settings {
        Settings {
            enabled: self.enabled,
            interface_id: self
                .interface_id
                .clone()
                .or_else(|| old.interface_id.clone()),
            instance_name: self
                .instance_name
                .clone()
                .or_else(|| old.instance_name.clone()),
            ..old.clone()
        }
    }
}
