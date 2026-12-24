use crate::runtime::{Control, ExtensionServices};
use base64::Engine;
use cap_std::fs::OpenOptions;
use mornye_network::HttpRequest;
use rquickjs::{Ctx, Function, Object};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::Cursor;
use std::sync::Arc;
use std::time::Duration;

fn probe_stream_quality(
    path: &str,
    network: Option<&Arc<mornye_network::NetworkSession>>,
    check: &dyn Fn() -> Result<(), String>,
) -> Result<mornye_core::media::AudioQuality, String> {
    let encoded = path
        .strip_prefix("mornye-stream://")
        .ok_or_else(|| "invalid stream reference".to_owned())?;
    let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .decode(encoded)
        .map_err(|error| error.to_string())?;
    let capture: Value =
        serde_json::from_slice(&decoded).map_err(|error| error.to_string())?;
    let url = capture
        .get("url")
        .and_then(Value::as_str)
        .filter(|url| url.starts_with("https://"))
        .ok_or_else(|| "invalid stream URL".to_owned())?;

    let mut headers = BTreeMap::new();
    if let Some(values) = capture.get("headers").and_then(Value::as_object) {
        for (name, value) in values {
            if let Some(value) = value.as_str() {
                headers.insert(name.clone(), value.to_owned());
            }
        }
    }
    headers.retain(|name, _| {
        !name.eq_ignore_ascii_case("range")
            && !name.eq_ignore_ascii_case("if-range")
            && !name.eq_ignore_ascii_case("accept-encoding")
    });
    headers.insert("Range".to_owned(), "bytes=0-262143".to_owned());
    headers.insert("Accept-Encoding".to_owned(), "identity".to_owned());
    let user_agent = headers
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("user-agent"))
        .map(|(_, value)| value.clone())
        .unwrap_or_else(|| "Mornye-Extension/1.0".to_owned());

    let network = network.ok_or_else(|| "network access unavailable".to_owned())?;
    network.validate_url(url)?;
    let mut response = network.open_stream(
        HttpRequest {
            url: url.to_owned(),
            method: "GET".to_owned(),
            body: String::new(),
            headers,
            default_json: false,
            user_agent,
        },
        Duration::from_secs(30),
        Duration::from_secs(10),
        || check(),
    )?;
    if response.response.status != 200 && response.response.status != 206 {
        return Err(format!(
            "stream probe returned HTTP {}",
            response.response.status
        ));
    }
    let header = |name: &str| {
        response
            .response
            .headers
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .and_then(|(_, values)| values.first())
            .map(String::as_str)
    };
    let total_size = if response.response.status == 206 {
        header("content-range")
            .and_then(|value| value.rsplit('/').next())
            .and_then(|value| value.parse::<i64>().ok())
            .unwrap_or(0)
    } else {
        header("content-length")
            .and_then(|value| value.parse::<i64>().ok())
            .unwrap_or(0)
    };
    drop(header);

    // Only read a bounded prefix. HttpStream drops the remaining response body
    // when it leaves scope, so a server ignoring Range cannot download a track.
    const PROBE_LIMIT: usize = 256 * 1024;
    let mut bytes = Vec::with_capacity(PROBE_LIMIT);
    let mut chunk = [0u8; 64 * 1024];
    while bytes.len() < PROBE_LIMIT {
        let capacity = (PROBE_LIMIT - bytes.len()).min(chunk.len());
        let count = response.read(&mut chunk[..capacity], || check())?;
        if count == 0 {
            break;
        }
        bytes.extend_from_slice(&chunk[..count]);
    }
    drop(response);

    let mut cursor = Cursor::new(bytes);
    let mut quality =
        mornye_core::media::probe_quality_with_size(&mut cursor, total_size, check)?;
    quality.bitrate = 0;
    if quality.duration <= 0 || quality.sample_rate <= 0 {
        return Err("remote audio duration could not be verified".to_owned());
    }
    Ok(quality)
}

pub(super) fn register<'js>(
    ctx: &Ctx<'js>,
    host: &Object<'js>,
    control: Arc<Control>,
    services: &ExtensionServices,
) -> rquickjs::Result<()> {
    let files = services
        .legacy_files
        .clone()
        .or_else(|| services.files.clone());
    let quality_files = files.clone();
    let quality_network = services.network.clone();
    let quality_control = Arc::clone(&control);
    host.set(
        "legacyQuality",
        Function::new(ctx.clone(), move |path: String| {
            let check = || quality_control.check().map_err(|error| error.to_string());
            if path.starts_with("mornye-stream://") {
                let quality = probe_stream_quality(
                    &path,
                    quality_network.as_ref(),
                    &check,
                );
                return match quality {
                    Ok(quality) => json!({
                        "bitDepth":quality.bit_depth,
                        "sampleRate":quality.sample_rate,
                        "totalSamples":quality.total_samples,
                        "duration":quality.duration,
                        "codec":quality.codec
                    })
                    .to_string(),
                    // A missing/invalid probe must not be mistaken for a full
                    // track. Qobuz treats this one-second sentinel as a
                    // duration mismatch and tries its next provider candidate.
                    Err(_) => json!({
                        "bitDepth":0,
                        "sampleRate":0,
                        "totalSamples":0,
                        "duration":1,
                        "codec":""
                    })
                    .to_string(),
                };
            }
            let result = (|| {
                check()?;
                let files = quality_files.as_ref().ok_or("file access unavailable")?;
                let path = files.resolve_legacy(&path)?;
                let mut file = path
                    .open(OpenOptions::new().read(true))
                    .map_err(|error| format!("failed to open file: {error}"))?;
                mornye_core::media::probe_quality(&mut file, &check)
            })();
            match result {
                Ok(quality) => json!({
                    "bitDepth":quality.bit_depth,"sampleRate":quality.sample_rate,
                    "totalSamples":quality.total_samples,"duration":quality.duration,
                    "codec":quality.codec
                }),
                Err(error) => json!({"error":error}),
            }
            .to_string()
        })?,
    )?;
    let cache = Arc::clone(&services.isrc);
    host.set(
        "legacyIsrc",
        Function::new(
            ctx.clone(),
            move |add: bool, directory: String, isrc: String, path: String| {
                let check = || control.check().map_err(|error| error.to_string());
                let (directory, isrc, path) = (directory.trim(), isrc.trim(), path.trim());
                let result = (|| {
                    if directory.is_empty() || isrc.is_empty() || (add && path.is_empty()) {
                        return Err(if add {
                            "outputDir, isrc, and filePath are required"
                        } else {
                            "outputDir and isrc are required"
                        }
                        .to_owned());
                    }
                    check()?;
                    let files = files.as_ref().ok_or("file access unavailable")?;
                    let directory = files.resolve_legacy(directory)?.display();
                    if add {
                        let path = files.resolve_legacy(path)?.display();
                        cache.add(&directory, isrc, &path, files.as_ref(), &check)?;
                        Ok(json!({"success":true}))
                    } else {
                        let path = cache.check(&directory, isrc, files.as_ref(), &check)?;
                        Ok(json!({"exists":!path.is_empty(),"filePath":path}))
                    }
                })();
                result
                    .unwrap_or_else(|error| json!({"error":error}))
                    .to_string()
            },
        )?,
    )?;
    Ok(())
}
