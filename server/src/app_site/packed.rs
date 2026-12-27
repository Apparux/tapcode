//! 網頁版資料夾的靜態檔。網頁版包裡的大檔只存 `.br`：瀏覽器接受 br 時由 `ServeDir` 直接送那一份；不接受時（以 http
//! 開啟區域網路位址的瀏覽器只接受 gzip）在這裡邊解壓邊送，接受 gzip 就即時壓成 gzip，不把整個檔放進記憶體。
//! 桌面用戶端附帶的網頁版只有原檔，大檔也在這裡壓縮。
use crate::http::Compressible;
use async_compression::{
    tokio::bufread::{BrotliDecoder, BrotliEncoder, GzipEncoder},
    Level,
};
use axum::{
    body::{Body, Bytes},
    extract::Request,
    http::{header, HeaderMap, HeaderValue, Method, StatusCode, Uri},
    response::{IntoResponse, Response},
};
use futures_util::{stream::try_unfold, TryStreamExt};
use std::{
    io,
    path::Path,
    sync::{Arc, LazyLock},
};
use tokio::{
    io::{AsyncBufRead, AsyncRead, AsyncReadExt, BufReader},
    runtime::Handle,
    sync::Semaphore,
    task::spawn_blocking,
};
use tokio_util::io::StreamReader;
use tower_http::{compression::Predicate, services::ServeDir};

/// 解壓與送出時一次處理多少。
const CHUNK: usize = 64 * 1024;

/// 跟其他回應的壓縮（http.rs 的 `CompressionLayer`）同一級：每次請求都要壓，不值得多花 CPU。
const LEVEL: Level = Level::Precise(4);

/// 同時解壓、壓縮的名額，同核心數：再多只是互相搶，還會佔住讀檔要用的執行緒。
static TURNS: LazyLock<Arc<Semaphore>> = LazyLock::new(|| Arc::new(Semaphore::new(turns())));

fn turns() -> usize {
    std::thread::available_parallelism().map_or(1, |cores| cores.get())
}

/// `reader` 的下一塊與 `reader` 本身；讀完時是空的一塊。
///
/// 一塊要算幾毫秒：更新網頁版後好幾台裝置同時重新載入時，在 tokio 的工作執行緒上算會把它們全部佔滿，終端輸入與事件
/// 都得等。改在阻塞用的執行緒上算，由作業系統分配時間，只有一個核心的主機也有效。每一塊各自等名額，算完就連同執行緒
/// 一起放掉，收得慢的瀏覽器不會擋住別人。
async fn next<R>(mut reader: R) -> io::Result<(Bytes, R)>
where
    R: AsyncRead + Send + Unpin + 'static,
{
    let turn = Arc::clone(&TURNS)
        .acquire_owned()
        .await
        .map_err(io::Error::other)?;
    spawn_blocking(move || {
        let _turn = turn;
        let mut chunk = Vec::with_capacity(CHUNK);
        Handle::current().block_on(reader.read_buf(&mut chunk))?;
        Ok((chunk.into(), reader))
    })
    .await?
}

fn stream(reader: impl AsyncRead + Send + Unpin + 'static) -> Body {
    Body::from_stream(try_unfold(reader, |reader| async {
        let (chunk, reader) = next(reader).await?;
        Ok::<_, io::Error>((!chunk.is_empty()).then_some((chunk, reader)))
    }))
}

/// 提供 `dir` 裡的一個檔。
pub(super) async fn serve(dir: &Path, request: Request) -> Response {
    let readable = matches!(*request.method(), Method::GET | Method::HEAD);
    let asked = readable.then(|| {
        (
            request.method().clone(),
            request.uri().clone(),
            request.headers().clone(),
        )
    });
    let response = match ServeDir::new(dir)
        .precompressed_br()
        .precompressed_gzip()
        .try_call(request)
        .await
    {
        Ok(response) => response.into_response(),
        Err(_) => return StatusCode::INTERNAL_SERVER_ERROR.into_response(),
    };
    match asked {
        Some((method, uri, headers)) if response.status() == StatusCode::NOT_FOUND => {
            match unpack(dir, &method, &uri, &headers).await {
                Ok(Some(unpacked)) => unpacked,
                Ok(None) => response,
                Err(_) => StatusCode::INTERNAL_SERVER_ERROR.into_response(),
            }
        }
        Some((Method::GET, _, headers)) => compress(response, &headers),
        _ => response,
    }
}

/// 只有原檔的大檔在這裡壓縮，結果與 http.rs 的 `CompressionLayer` 相同；它在工作執行緒上壓，小的留給它。
fn compress(response: Response, headers: &HeaderMap) -> Response {
    let large = response
        .headers()
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok()?.parse::<usize>().ok())
        .is_some_and(|size| size > CHUNK);
    if !large
        || response.status() != StatusCode::OK
        || response.headers().contains_key(header::CONTENT_ENCODING)
        || !Compressible.should_compress(&response)
    {
        return response;
    }
    let (br, gzip) = (accepts(headers, &["br"]), accepts_gzip(headers));
    if !br && !gzip {
        return response;
    }
    let (mut parts, body) = response.into_parts();
    let out = &mut parts.headers;
    out.remove(header::CONTENT_LENGTH);
    out.remove(header::ACCEPT_RANGES);
    out.insert(header::VARY, HeaderValue::from_static("accept-encoding"));
    let encoding = HeaderValue::from_static(if br { "br" } else { "gzip" });
    out.insert(header::CONTENT_ENCODING, encoding);
    let plain = reader(body);
    let body = if br {
        stream(BrotliEncoder::with_quality(plain, LEVEL))
    } else {
        stream(GzipEncoder::with_quality(plain, LEVEL))
    };
    Response::from_parts(parts, body)
}

/// 向 `ServeDir` 要 `.br` 那一份：路徑的檢查、內容型別、修改時間與條件式請求的判斷都沿用它的。
async fn packed(dir: &Path, uri: &Uri, headers: &HeaderMap) -> io::Result<Response> {
    let mut request = Request::new(Body::empty());
    *request.uri_mut() = uri.clone();
    let asked = request.headers_mut();
    asked.insert(header::ACCEPT_ENCODING, HeaderValue::from_static("br"));
    for name in [header::IF_MODIFIED_SINCE, header::IF_UNMODIFIED_SINCE] {
        if let Some(value) = headers.get(&name) {
            asked.insert(name, value.clone());
        }
    }
    ServeDir::new(dir)
        .precompressed_br()
        .try_call(request)
        .await
        .map(IntoResponse::into_response)
}

fn reader(body: Body) -> impl AsyncBufRead + Send + Unpin {
    StreamReader::new(body.into_data_stream().map_err(io::Error::other))
}

fn decoder(body: Body) -> BrotliDecoder<impl AsyncBufRead + Send + Unpin> {
    BrotliDecoder::new(reader(body))
}

/// 解壓之後的大小。`.br` 裡沒有記，要整份解開才知道；解開的內容不留。
async fn unpacked_len(dir: &Path, uri: &Uri) -> io::Result<u64> {
    let body = packed(dir, uri, &HeaderMap::new()).await?.into_body();
    let (mut plain, mut size) = (decoder(body), 0);
    loop {
        let (chunk, rest) = next(plain).await?;
        if chunk.is_empty() {
            return Ok(size);
        }
        size += chunk.len() as u64;
        plain = rest;
    }
}

/// 只有 `.br` 而瀏覽器不接受 br 時的回應；連 `.br` 也沒有時是 `None`。
async fn unpack(
    dir: &Path,
    method: &Method,
    uri: &Uri,
    headers: &HeaderMap,
) -> io::Result<Option<Response>> {
    let found = packed(dir, uri, headers).await?;
    match found.status() {
        StatusCode::OK if found.headers().contains_key(header::CONTENT_ENCODING) => {}
        StatusCode::NOT_MODIFIED | StatusCode::PRECONDITION_FAILED => return Ok(Some(found)),
        _ => return Ok(None),
    }
    let (mut parts, body) = found.into_parts();
    let out = &mut parts.headers;
    out.remove(header::CONTENT_ENCODING);
    out.remove(header::CONTENT_LENGTH);
    out.insert(header::VARY, HeaderValue::from_static("accept-encoding"));
    let range = headers.get(header::RANGE);
    if range.is_none() && accepts_gzip(headers) {
        out.insert(header::CONTENT_ENCODING, HeaderValue::from_static("gzip"));
        out.remove(header::ACCEPT_RANGES);
        let body = if method == Method::HEAD {
            // 大小要壓完才知道：不能給長度是 0 的內容，否則會多一個 Content-Length: 0。
            stream(tokio::io::empty())
        } else {
            let plain = BufReader::with_capacity(CHUNK, decoder(body));
            stream(GzipEncoder::with_quality(plain, LEVEL))
        };
        return Ok(Some(Response::from_parts(parts, body)));
    }
    let size = unpacked_len(dir, uri).await?;
    let (start, length) = match range {
        None => (0, size),
        Some(range) => {
            let ranges = range.to_str().ok().and_then(|range| {
                http_range_header::parse_range_header(range)
                    .and_then(|parsed| parsed.validate(size))
                    .ok()
            });
            // 一次要好幾段的不支援，跟 `ServeDir` 一樣。
            let Some([range]) = ranges.as_deref() else {
                parts.status = StatusCode::RANGE_NOT_SATISFIABLE;
                out.insert(
                    header::CONTENT_RANGE,
                    header_value(format!("bytes */{size}")),
                );
                return Ok(Some(Response::from_parts(parts, Body::empty())));
            };
            parts.status = StatusCode::PARTIAL_CONTENT;
            out.insert(
                header::CONTENT_RANGE,
                header_value(format!("bytes {}-{}/{size}", range.start(), range.end())),
            );
            (*range.start(), range.end() - range.start() + 1)
        }
    };
    out.insert(header::CONTENT_LENGTH, HeaderValue::from(length));
    if method == Method::HEAD {
        return Ok(Some(Response::from_parts(parts, Body::empty())));
    }
    let (mut plain, mut skip) = (decoder(body), start);
    while skip > 0 {
        let (chunk, rest) = next(plain.take(skip)).await?;
        plain = rest.into_inner();
        if chunk.is_empty() {
            break;
        }
        skip -= chunk.len() as u64;
    }
    Ok(Some(Response::from_parts(
        parts,
        stream(plain.take(length)),
    )))
}

/// 由數字組成的標頭，一定合法。
fn header_value(text: String) -> HeaderValue {
    HeaderValue::from_str(&text).expect("range header")
}

fn accepts_gzip(headers: &HeaderMap) -> bool {
    accepts(headers, &["gzip", "x-gzip"])
}

fn accepts(headers: &HeaderMap, names: &[&str]) -> bool {
    headers
        .get_all(header::ACCEPT_ENCODING)
        .iter()
        .filter_map(|value| value.to_str().ok())
        .flat_map(|value| value.split(','))
        .any(|item| {
            let mut parts = item.split(';').map(str::trim);
            let named = parts
                .next()
                .is_some_and(|name| names.iter().any(|wanted| name.eq_ignore_ascii_case(wanted)));
            let refused = parts.any(|part| {
                part.to_ascii_lowercase()
                    .strip_prefix("q=")
                    .and_then(|q| q.trim().parse::<f32>().ok())
                    .is_some_and(|q| q <= 0.0)
            });
            named && !refused
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, UNIX_EPOCH};
    use tokio::{io::AsyncWriteExt, time::timeout};

    /// 超過一次處理的大小、壓得小、又看得出位置的內容。
    fn sample() -> Vec<u8> {
        (0..40_000u32)
            .flat_map(|n| format!("{n:08};").into_bytes())
            .collect()
    }

    async fn brotli(plain: &[u8]) -> Vec<u8> {
        let mut encoder = async_compression::tokio::write::BrotliEncoder::new(Vec::new());
        encoder.write_all(plain).await.unwrap();
        encoder.shutdown().await.unwrap();
        encoder.into_inner()
    }

    async fn gunzip(packed: &[u8]) -> Vec<u8> {
        let mut plain = Vec::new();
        async_compression::tokio::bufread::GzipDecoder::new(packed)
            .read_to_end(&mut plain)
            .await
            .unwrap();
        plain
    }

    /// `main.dart.js` 只有 `.br`，`both.js` 原檔與 `.br` 都有。
    async fn pages() -> (tempfile::TempDir, Vec<u8>, Vec<u8>) {
        let dir = tempfile::tempdir().unwrap();
        let plain = sample();
        let packed = brotli(&plain).await;
        std::fs::write(dir.path().join("main.dart.js.br"), &packed).unwrap();
        std::fs::write(dir.path().join("both.js.br"), &packed).unwrap();
        std::fs::write(dir.path().join("both.js"), &plain).unwrap();
        std::fs::write(dir.path().join("module.wasm.br"), &packed).unwrap();
        (dir, plain, packed)
    }

    async fn ask(dir: &Path, method: Method, path: &str, headers: &[(&str, &str)]) -> Response {
        let mut request = Request::builder().method(method).uri(path);
        for (name, value) in headers {
            request = request.header(*name, *value);
        }
        serve(dir, request.body(Body::empty()).unwrap()).await
    }

    async fn bytes(response: Response) -> Vec<u8> {
        axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap()
            .to_vec()
    }

    #[tokio::test]
    async fn a_packed_file_is_sent_as_is_or_unpacked_by_what_the_browser_accepts() {
        let (dir, plain, packed) = pages().await;
        let browser = [("accept-encoding", "gzip, deflate, br, zstd")];
        let response = ask(dir.path(), Method::GET, "/main.dart.js", &browser).await;
        assert_eq!(response.status(), 200);
        assert_eq!(response.headers()["content-encoding"], "br");
        assert_eq!(
            response.headers()["content-length"],
            packed.len().to_string()
        );
        assert_eq!(bytes(response).await, packed);

        // http 開啟區域網路位址的瀏覽器：即時壓成 gzip，型別照原檔。
        let lan = [("accept-encoding", "gzip, deflate")];
        for (path, kind) in [
            ("/main.dart.js", "text/javascript"),
            ("/module.wasm", "application/wasm"),
        ] {
            let response = ask(dir.path(), Method::GET, path, &lan).await;
            assert_eq!(response.status(), 200);
            assert_eq!(response.headers()["content-encoding"], "gzip");
            assert_eq!(response.headers()["content-type"], kind);
            assert_eq!(response.headers()["vary"], "accept-encoding");
            assert!(response.headers().contains_key("last-modified"));
            assert!(!response.headers().contains_key("content-length"));
            let sent = bytes(response).await;
            assert!(sent.len() < plain.len() / 2);
            assert_eq!(gunzip(&sent).await, plain);
        }

        // 什麼都不接受（包括明白拒絕 br 與 gzip）：給原檔的內容與大小。
        for headers in [
            &[][..],
            &[("accept-encoding", "br;q=0, gzip;q=0")][..],
            &[("accept-encoding", "identity")][..],
        ] {
            let response = ask(dir.path(), Method::GET, "/main.dart.js", headers).await;
            assert_eq!(response.status(), 200);
            assert!(!response.headers().contains_key("content-encoding"));
            assert_eq!(
                response.headers()["content-length"],
                plain.len().to_string()
            );
            assert_eq!(bytes(response).await, plain);
        }
    }

    #[tokio::test]
    async fn head_ranges_and_conditional_requests_match_a_file_that_still_has_its_original() {
        let (dir, plain, _) = pages().await;
        let stamp = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        for name in ["both.js", "main.dart.js.br"] {
            std::fs::File::options()
                .write(true)
                .open(dir.path().join(name))
                .unwrap()
                .set_modified(stamp)
                .unwrap();
        }
        let last = plain.len() - 1;
        let from_end = format!("bytes={}-", last - 4);
        let past_end = format!("bytes={}-", plain.len());
        let cases: Vec<Vec<(&str, &str)>> = vec![
            vec![],
            vec![("range", "bytes=0-0")],
            vec![("range", "bytes=70000-140000")],
            vec![("range", "bytes=-12")],
            vec![("range", &from_end)],
            vec![("range", &past_end)],
            vec![("range", "bytes=0-1,4-5")],
            vec![("range", "lines=1-2")],
            vec![("if-modified-since", "Tue, 14 Nov 2023 22:13:20 GMT")],
            vec![("if-modified-since", "Tue, 14 Nov 2023 22:13:19 GMT")],
            vec![("if-unmodified-since", "Tue, 14 Nov 2023 22:13:19 GMT")],
        ];
        for headers in &cases {
            for method in [Method::GET, Method::HEAD] {
                let kept = ask(dir.path(), method.clone(), "/both.js", headers).await;
                let only = ask(dir.path(), method.clone(), "/main.dart.js", headers).await;
                assert_eq!(only.status(), kept.status(), "{method} {headers:?}");
                for name in [
                    "content-type",
                    "content-length",
                    "content-range",
                    "accept-ranges",
                    "last-modified",
                    "content-encoding",
                ] {
                    // 一次要好幾段時 `ServeDir` 另附一句英文說明，這裡沒有內容。
                    if name == "content-length" && kept.status() == 416 {
                        continue;
                    }
                    assert_eq!(
                        only.headers().get(name),
                        kept.headers().get(name),
                        "{method} {headers:?} {name}"
                    );
                }
                if kept.status() != 416 {
                    assert_eq!(bytes(only).await, bytes(kept).await, "{method} {headers:?}");
                }
            }
        }
        // 只要一段時不壓縮：gzip 的位置對不上原檔的位置。
        let part = ask(
            dir.path(),
            Method::GET,
            "/main.dart.js",
            &[("range", "bytes=9-17"), ("accept-encoding", "gzip")],
        )
        .await;
        assert_eq!(part.status(), 206);
        assert!(!part.headers().contains_key("content-encoding"));
        assert_eq!(bytes(part).await, b"00000001;");
        // HEAD 而會壓成 gzip 時不知道大小，不報 0。
        let head = ask(
            dir.path(),
            Method::HEAD,
            "/main.dart.js",
            &[("accept-encoding", "gzip")],
        )
        .await;
        assert_eq!(head.status(), 200);
        assert_eq!(head.headers()["content-encoding"], "gzip");
        assert!(!head.headers().contains_key("content-length"));
        assert!(bytes(head).await.is_empty());
    }

    /// 壓不小的內容：壓成 gzip 也要分好幾塊送。
    async fn noisy(dir: &Path) -> Vec<u8> {
        let mut state = 0x9e37_79b9_u32;
        let plain: Vec<u8> = (0..400_000)
            .map(|_| {
                state ^= state << 13;
                state ^= state >> 17;
                state ^= state << 5;
                state as u8
            })
            .collect();
        let mut encoder = async_compression::tokio::write::BrotliEncoder::with_quality(
            Vec::new(),
            Level::Fastest,
        );
        encoder.write_all(&plain).await.unwrap();
        encoder.shutdown().await.unwrap();
        std::fs::write(dir.join("noisy.wasm.br"), encoder.into_inner()).unwrap();
        plain
    }

    /// 桌面用戶端附帶的網頁版只有原檔：大檔在這裡壓縮，小檔、已經壓縮過的類型與只要一段的照原樣。
    #[tokio::test]
    async fn a_large_original_without_packed_copies_is_compressed_here() {
        let (dir, plain, _) = pages().await;
        std::fs::write(dir.path().join("engine.wasm"), &plain).unwrap();
        std::fs::write(dir.path().join("photo.png"), &plain).unwrap();
        std::fs::write(dir.path().join("small.js"), &plain[..CHUNK]).unwrap();
        for (accepted, encoding) in [
            ("gzip, deflate, br, zstd", "br"),
            ("gzip, deflate", "gzip"),
            ("gzip, br;q=0", "gzip"),
        ] {
            let headers = [("accept-encoding", accepted)];
            let response = ask(dir.path(), Method::GET, "/engine.wasm", &headers).await;
            assert_eq!(response.status(), 200);
            assert_eq!(response.headers()["content-encoding"], encoding);
            assert_eq!(response.headers()["content-type"], "application/wasm");
            assert_eq!(response.headers()["vary"], "accept-encoding");
            assert!(response.headers().contains_key("last-modified"));
            for name in ["content-length", "accept-ranges"] {
                assert!(!response.headers().contains_key(name), "{name}");
            }
            let sent = bytes(response).await;
            assert!(sent.len() < plain.len() / 2);
            let unpacked = if encoding == "br" {
                let mut whole = Vec::new();
                BrotliDecoder::new(&sent[..])
                    .read_to_end(&mut whole)
                    .await
                    .unwrap();
                whole
            } else {
                gunzip(&sent).await
            };
            assert!(unpacked == plain, "{accepted}");
        }
        for (path, headers, size) in [
            ("/engine.wasm", &[][..], plain.len()),
            ("/engine.wasm", &[GZIP, ("range", "bytes=9-17")], 9),
            ("/photo.png", &[GZIP], plain.len()),
            ("/small.js", &[GZIP], CHUNK),
        ] {
            let response = ask(dir.path(), Method::GET, path, headers).await;
            assert!(!response.headers().contains_key("content-encoding"));
            assert_eq!(response.headers()["content-length"], size.to_string());
            assert_eq!(bytes(response).await.len(), size, "{path}");
        }
    }

    const GZIP: (&str, &str) = ("accept-encoding", "gzip");
    const SOON: Duration = Duration::from_secs(20);

    /// 更新網頁版後許多裝置同時重新載入，有的收到一半就停住（網路慢、進到背景）：不佔著名額，別人照樣拿得到完整的內容。
    #[tokio::test]
    async fn browsers_that_stop_reading_do_not_hold_up_the_others() {
        let (dir, _, _) = pages().await;
        let plain = noisy(dir.path()).await;
        let kinds: [&[(&str, &str)]; 3] = [&[GZIP], &[], &[("range", "bytes=70000-")]];
        let mut stalled = Vec::new();
        for headers in kinds.iter().cycle().take(3 * (turns() + 1)) {
            let response = ask(dir.path(), Method::GET, "/noisy.wasm", headers).await;
            let mut body = response.into_body().into_data_stream();
            let first = timeout(SOON, body.try_next()).await.unwrap().unwrap();
            assert!(first.is_some_and(|chunk| chunk.len() < plain.len() / 2));
            stalled.push(body);
        }
        let response = ask(dir.path(), Method::GET, "/noisy.wasm", &[GZIP]).await;
        let sent = timeout(SOON, bytes(response)).await.unwrap();
        assert_eq!(gunzip(&sent).await, plain);
        let response = ask(dir.path(), Method::GET, "/noisy.wasm", &[]).await;
        assert_eq!(timeout(SOON, bytes(response)).await.unwrap(), plain);
        // 停住的繼續收，內容仍是接下去的那一段。
        let mut rest = Vec::new();
        while let Some(chunk) = stalled[1].try_next().await.unwrap() {
            rest.extend_from_slice(&chunk);
        }
        assert!(plain.ends_with(&rest) && rest.len() > plain.len() / 2);
    }

    /// 名額用完時，要解壓與壓縮的都等著（包括算大小、跳過 Range 前面的那一段），其他的不受影響；等到一半斷線的不留下名額。
    #[tokio::test]
    async fn unpacking_waits_for_a_turn_and_leaves_none_behind_when_the_browser_goes_away() {
        const BRIEF: Duration = Duration::from_millis(100);
        let (dir, plain, packed) = pages().await;
        let all = Arc::clone(&TURNS)
            .acquire_many_owned(turns() as u32)
            .await
            .unwrap();
        for (path, headers, whole) in [
            ("/main.dart.js", &[("accept-encoding", "br")][..], &packed),
            ("/both.js", &[], &plain),
        ] {
            let response = ask(dir.path(), Method::GET, path, headers).await;
            assert_eq!(&timeout(SOON, bytes(response)).await.unwrap(), whole);
        }
        for method in [Method::HEAD, Method::GET] {
            for headers in [&[][..], &[("range", "bytes=70000-")]] {
                let waiting = ask(dir.path(), method.clone(), "/main.dart.js", headers);
                assert!(timeout(BRIEF, waiting).await.is_err(), "{method}");
            }
        }
        for path in ["/main.dart.js", "/both.js"] {
            let gone = ask(dir.path(), Method::GET, path, &[GZIP]).await;
            assert!(timeout(BRIEF, bytes(gone)).await.is_err(), "{path}");
        }
        let response = ask(dir.path(), Method::GET, "/main.dart.js", &[GZIP]).await;
        let mut waiting = std::pin::pin!(bytes(response));
        assert!(timeout(BRIEF, &mut waiting).await.is_err());
        drop(all);
        let sent = timeout(SOON, waiting).await.unwrap();
        assert_eq!(gunzip(&sent).await, plain);
        let response = ask(dir.path(), Method::GET, "/main.dart.js", &[]).await;
        assert_eq!(timeout(SOON, bytes(response)).await.unwrap(), plain);
        let returned = TURNS.acquire_many(turns() as u32);
        assert!(timeout(SOON, returned).await.is_ok());
    }

    #[tokio::test]
    async fn a_missing_or_broken_packed_file_is_not_passed_off_as_a_page() {
        let (dir, _, packed) = pages().await;
        let app = dir.path().join("app-web");
        std::fs::create_dir(&app).unwrap();
        std::fs::write(app.join("cut.js.br"), &packed[..packed.len() / 2]).unwrap();
        for path in ["/none.js", "/../main.dart.js", "/%2e%2e/main.dart.js"] {
            let response = ask(&app, Method::GET, path, &[]).await;
            assert_eq!(response.status(), 404, "{path}");
        }
        let response = ask(&app, Method::GET, "/cut.js", &[]).await;
        assert_eq!(response.status(), 500);
        let response = ask(dir.path(), Method::POST, "/main.dart.js", &[]).await;
        assert_eq!(response.status(), 405);
    }
}
