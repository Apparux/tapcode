//! 供應商表單只修改它管理的鍵；其餘 TOML 表格、註解與驗證設定交給 toml_edit 原樣保留。
use anyhow::{bail, Context, Result};
use serde_json::Value;
use toml_edit::{value, DocumentMut, Item, Table, TableLike};

fn replace(table: &mut dyn TableLike, key: &str, mut item: Item) {
    // 字串與布林都保留同行註解，避免切換驗證方式時移除使用者的說明。
    if let Some(decor) = table
        .get(key)
        .and_then(Item::as_value)
        .map(|v| v.decor().clone())
    {
        if let Some(v) = item.as_value_mut() {
            *v.decor_mut() = decor;
        }
    }
    table.insert(key, item);
}

fn identifier(id: &str) -> Result<()> {
    if id.is_empty()
        || id.len() > 64
        || !id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
    {
        bail!("标识名称须为 1 至 64 个字母、数字、下划线或连字符");
    }
    if matches!(id, "openai" | "ollama" | "lmstudio") {
        bail!("不能修改内置供应者，请使用其他标识名称");
    }
    Ok(())
}

fn text<'a>(edit: &'a Value, key: &str) -> Result<&'a str> {
    edit[key].as_str().context("供应者操作格式有误")
}

/// Tap-Code 的配置也可能透過 -c 選供應商；刪除前阻擋仍有引用的項目，避免下次啟動才失敗。
pub fn check_profiles(edit: &Value, profiles: &[crate::agents::Profile]) -> Result<()> {
    if edit["type"] != "provider" || edit["action"] != "delete" {
        return Ok(());
    }
    let id = text(edit, "id")?;
    for profile in profiles {
        let args = &profile.args;
        for (index, arg) in args.iter().enumerate() {
            let setting = if arg == "-c" || arg == "--config" {
                args.get(index + 1).map(String::as_str)
            } else {
                arg.strip_prefix("--config=")
                    .or_else(|| arg.strip_prefix("-c="))
            };
            let Some((name, raw)) = setting.and_then(|s| s.split_once('=')) else {
                continue;
            };
            if name.trim() == "model_provider" && raw.trim().trim_matches(['\'', '"']) == id {
                bail!("配置「{}」正在使用此供应者，请先更改该配置", profile.name);
            }
        }
    }
    Ok(())
}

pub fn edit(content: &str, edit: &Value) -> Result<String> {
    if edit["type"] != "provider" {
        bail!("不支持此设置操作");
    }
    let action = text(edit, "action")?;
    let id = text(edit, "id")?;
    if matches!(action, "create" | "copy") {
        identifier(id)?;
    } else if matches!(id, "openai" | "ollama" | "lmstudio") {
        bail!("不能修改内置供应者，请在原文中维护此设置");
    }
    let mut document = content
        .parse::<DocumentMut>()
        .context("config.toml 格式有误，请在原文中修正")?;
    if action == "delete" {
        if document.get("model_provider").and_then(Item::as_str) == Some(id) {
            bail!("此供应者正在使用，请先选择其他供应者");
        }
        if let Some(profiles) = document.get("profiles").and_then(Item::as_table_like) {
            for (_, profile) in profiles.iter() {
                if profile.get("model_provider").and_then(Item::as_str) == Some(id) {
                    bail!("Codex 配置正在使用此供应者，请先更改该配置");
                }
            }
        }
    }
    if document.get("model_providers").is_none() {
        if action != "create" {
            bail!("供应者不存在，请重新读取设置");
        }
        document["model_providers"] = Item::Table(Table::new());
    }
    let providers = document["model_providers"]
        .as_table_like_mut()
        .context("model_providers 格式有误，请在原文中修正")?;
    match action {
        "create" | "copy" => {
            if providers.contains_key(id) {
                bail!("标识名称已存在");
            }
            let item = if action == "copy" {
                let source = text(edit, "source")?;
                providers.get(source).cloned().context("来源供应者不存在")?
            } else {
                let mut table = Table::new();
                table["name"] = value(id);
                table["wire_api"] = value("responses");
                Item::Table(table)
            };
            providers.insert(id, item);
        }
        "update" | "delete" => {
            if !providers.contains_key(id) {
                bail!("供应者不存在，请重新读取设置");
            }
        }
        _ => bail!("不支持此供应者操作"),
    }
    if action == "delete" {
        providers.remove(id);
    } else if let Some(fields) = edit.get("fields") {
        let fields = fields.as_object().context("供应者字段格式有误")?;
        let provider = providers
            .get_mut(id)
            .and_then(Item::as_table_like_mut)
            .context("供应者格式有误，请在原文中修正")?;
        let auth_keys = ["envKey", "bearerToken", "requiresOpenaiAuth"];
        let header_auth = ["http_headers", "env_http_headers"].iter().any(|key| {
            provider
                .get(key)
                .and_then(Item::as_table_like)
                .is_some_and(|headers| {
                    headers
                        .iter()
                        .any(|(name, _)| crate::agents::current::secret_key(name))
                })
        });
        if (provider.contains_key("auth") || provider.contains_key("gateway_oauth") || header_auth)
            && auth_keys.iter().any(|k| fields.contains_key(*k))
        {
            bail!("此供应者使用高级验证，请在原文中修改验证设置");
        }
        for (field, next) in fields {
            let key = match field.as_str() {
                "name" => "name",
                "baseUrl" => "base_url",
                "envKey" => "env_key",
                "bearerToken" => "experimental_bearer_token",
                "requiresOpenaiAuth" => "requires_openai_auth",
                "wireApi" => "wire_api",
                _ => bail!("不支持此供应者字段：{field}"),
            };
            if next.is_null() || next.as_str() == Some("") {
                provider.remove(key);
                continue;
            }
            if field == "requiresOpenaiAuth" {
                replace(
                    provider,
                    key,
                    value(next.as_bool().context("验证方式格式有误")?),
                );
                continue;
            }
            let input = next.as_str().context("供应者字段须为文字")?;
            if input.contains(['\n', '\r', '\0']) {
                bail!("不能包含换行或空字符");
            }
            match field.as_str() {
                "baseUrl" => {
                    let url = reqwest::Url::parse(input).context("API 地址格式有误")?;
                    if !matches!(url.scheme(), "http" | "https")
                        || url.host_str().is_none()
                        || url.fragment().is_some()
                    {
                        bail!("请输入完整的 HTTP 或 HTTPS 地址");
                    }
                }
                "envKey" => {
                    if input.is_empty()
                        || !input.bytes().enumerate().all(|(i, c)| {
                            c == b'_' || c.is_ascii_alphabetic() || (i > 0 && c.is_ascii_digit())
                        })
                    {
                        bail!("环境变量名称格式有误");
                    }
                }
                "name" if input.chars().count() > 80 => bail!("显示名称不能超过 80 个字"),
                "wireApi" if input != "responses" => bail!("仅支持 Responses 协议"),
                _ => {}
            }
            replace(provider, key, value(input));
        }
        let modes = usize::from(
            provider
                .get("env_key")
                .and_then(Item::as_str)
                .is_some_and(|s| !s.is_empty()),
        ) + usize::from(
            provider
                .get("experimental_bearer_token")
                .and_then(Item::as_str)
                .is_some_and(|s| !s.is_empty()),
        ) + usize::from(
            provider.get("requires_openai_auth").and_then(Item::as_bool) == Some(true),
        );
        if modes > 1 && auth_keys.iter().any(|key| fields.contains_key(*key)) {
            bail!("验证方式冲突，请只保留一种验证方式");
        }
    }
    let result = document.to_string();
    result
        .parse::<toml::Table>()
        .context("供应者设置格式有误")?;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const CONFIG: &str = "# 我的设置\nmodel_provider = \"proxy\"\nmodel = \"test-model\"\n[model_providers.proxy]\nname = \"旧名称\" # 保留备注\nbase_url = \"https://example.com/v1\"\nexperimental_bearer_token = \"old-key\"\ncustom_value = 42\n[model_providers.proxy.http_headers]\nX-Tenant = \"example\"\n[mcp_servers.demo]\ncommand = \"demo\"\n";

    #[test]
    fn editing_preserves_unknown_fields_headers_comments_and_other_tables() {
        let next = edit(CONFIG, &json!({"type":"provider","action":"update","id":"proxy","fields":{"name":"新名称","baseUrl":"https://new.example/v1"}})).unwrap();
        assert!(next.contains("# 我的设置"));
        assert!(next.contains("name = \"新名称\" # 保留备注"));
        assert!(next.contains("custom_value = 42"));
        assert!(next.contains("X-Tenant = \"example\""));
        assert!(next.contains("[mcp_servers.demo]"));
    }

    #[test]
    fn switching_auth_is_atomic_and_does_not_keep_the_old_secret() {
        let next = edit(CONFIG, &json!({"type":"provider","action":"update","id":"proxy","fields":{"envKey":"PROXY_KEY","bearerToken":null,"requiresOpenaiAuth":false}})).unwrap();
        assert!(next.contains("env_key = \"PROXY_KEY\""));
        assert!(!next.contains("old-key"));
        assert!(edit(CONFIG, &json!({"type":"provider","action":"update","id":"proxy","fields":{"envKey":"PROXY_KEY"}})).is_err());
    }

    #[test]
    fn copy_preserves_advanced_settings_and_delete_rejects_active_references() {
        let copied = edit(
            CONFIG,
            &json!({"type":"provider","action":"copy","source":"proxy","id":"backup"}),
        )
        .unwrap();
        let table: toml::Table = copied.parse().unwrap();
        assert_eq!(
            table["model_providers"]["proxy"],
            table["model_providers"]["backup"]
        );
        assert!(edit(
            CONFIG,
            &json!({"type":"provider","action":"delete","id":"proxy"})
        )
        .unwrap_err()
        .to_string()
        .contains("正在使用"));
        let deleted = edit(
            &copied,
            &json!({"type":"provider","action":"delete","id":"backup"}),
        )
        .unwrap();
        assert!(!deleted.contains("[model_providers.backup]"));
        assert!(deleted.contains("[model_providers.proxy.http_headers]"));
    }

    #[test]
    fn malformed_or_conflicting_edits_are_rejected() {
        for id in ["", "a.b", "openai", "../proxy"] {
            assert!(edit("", &json!({"type":"provider","action":"create","id":id})).is_err());
        }
        for (key, value) in [
            ("baseUrl", "file:///tmp/key"),
            ("baseUrl", "not-url"),
            ("envKey", "3KEY"),
            ("name", "a\nb"),
            ("wireApi", "chat"),
        ] {
            assert!(edit(
                CONFIG,
                &json!({"type":"provider","action":"update","id":"proxy","fields":{key:value}})
            )
            .is_err());
        }
        assert!(edit(
            "broken = [",
            &json!({"type":"provider","action":"create","id":"new"})
        )
        .is_err());
        assert!(edit(
            CONFIG,
            &json!({"type":"provider","action":"create","id":"proxy"})
        )
        .is_err());
    }

    #[test]
    fn managed_auth_and_profiles_cannot_be_silently_removed() {
        let managed = "[model_providers.proxy]\nname=\"Proxy\"\n[model_providers.proxy.auth]\ncommand=\"token-helper\"\n";
        assert!(edit(
            managed,
            &json!({"type":"provider","action":"update","id":"proxy","fields":{"envKey":"NEW_KEY"}})
        )
        .is_err());
        let named = "[profiles.review]\nmodel_provider=\"proxy\"\n[model_providers.proxy]\nname=\"Proxy\"\n";
        assert!(edit(
            named,
            &json!({"type":"provider","action":"delete","id":"proxy"})
        )
        .is_err());
        let profile = crate::agents::Profile {
            name: "备用".into(),
            args: vec!["-c".into(), "model_provider=\"proxy\"".into()],
            ..Default::default()
        };
        assert!(check_profiles(
            &json!({"type":"provider","action":"delete","id":"proxy"}),
            &[profile]
        )
        .is_err());
        for header in ["http_headers", "env_http_headers"] {
            let content = format!("[model_providers.proxy]\n{header} = {{ Authorization = \"example\", X-Tenant = \"tenant\" }}\n");
            assert!(edit(&content, &json!({"type":"provider","action":"update","id":"proxy","fields":{"envKey":"NEW_KEY"}})).is_err());
        }
    }

    #[test]
    fn boolean_edits_preserve_comments_and_existing_quoted_ids_can_be_edited() {
        let content =
            "[model_providers.\"custom.proxy\"]\nrequires_openai_auth = false # 保留驗證說明\n";
        let next = edit(content, &json!({"type":"provider","action":"update","id":"custom.proxy","fields":{"requiresOpenaiAuth":true}})).unwrap();
        assert!(next.contains("requires_openai_auth = true # 保留驗證說明"));
    }

    #[test]
    fn inline_provider_tables_keep_unknown_values_when_edited_and_copied() {
        let content = "model_providers = { proxy = { name = 'Proxy', base_url = 'https://example.com', tenant = 42 } } # 保留行內表\n";
        let updated = edit(content, &json!({"type":"provider","action":"update","id":"proxy","fields":{"name":"New Proxy"}})).unwrap();
        let copied = edit(
            &updated,
            &json!({"type":"provider","action":"copy","id":"backup","source":"proxy"}),
        )
        .unwrap();
        let config: toml::Table = copied.parse().unwrap();
        assert_eq!(
            config["model_providers"]["backup"]["tenant"].as_integer(),
            Some(42)
        );
        assert_eq!(
            config["model_providers"]["proxy"]["name"].as_str(),
            Some("New Proxy")
        );
        assert!(copied.contains("# 保留行內表"));
    }
}
