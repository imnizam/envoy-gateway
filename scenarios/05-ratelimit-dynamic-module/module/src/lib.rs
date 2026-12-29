//! redis-ratelimit: an Envoy HTTP dynamic module that enforces a fixed-window
//! request limit per client, with the counters kept in Redis so that every
//! Envoy replica shares the same budget.
//!
//! Flow per request:
//!   1. on_request_headers: work out the client key (a request header, or the
//!      client IP), hand an INCR job to a background Redis worker thread and
//!      pause the request (StopIteration). Envoy's worker thread never blocks.
//!   2. The worker runs `INCR key; EXPIRE key <window>` and commits the new
//!      counter value back to the filter as the scheduler event id.
//!   3. on_scheduled: counter <= limit -> resume the request;
//!      counter >  limit -> reply 429 with rate-limit headers.
//!
//! Filter config (JSON, passed from EnvoyExtensionPolicy.spec.dynamicModule[].config):
//!   {
//!     "redis_url": "redis://redis.redis-system.svc.cluster.local:6379",
//!     "requests_per_unit": 5,
//!     "unit_seconds": 60,
//!     "key_header": "x-user-id",      // optional; client IP is used when absent
//!     "key_prefix": "rl",             // optional
//!     "failure_mode_deny": false,     // optional; true = 503 when Redis is down
//!     "workers": 4                    // optional; Redis worker threads
//!   }

use envoy_proxy_dynamic_modules_rust_sdk::*;
use serde::Deserialize;
use std::cell::Cell;
use std::sync::{mpsc, Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

declare_init_functions!(init, new_http_filter_config_fn);

const FILTER_NAME: &str = "redis-ratelimit";
/// Event id used to signal "Redis call failed".
const REDIS_ERROR: u64 = u64::MAX;

fn init() -> bool {
  true
}

fn default_unit() -> u64 {
  60
}
fn default_prefix() -> String {
  "rl".to_string()
}
fn default_workers() -> usize {
  4
}

#[derive(Deserialize, Debug)]
struct Config {
  redis_url: String,
  requests_per_unit: u64,
  #[serde(default = "default_unit")]
  unit_seconds: u64,
  #[serde(default)]
  key_header: Option<String>,
  #[serde(default = "default_prefix")]
  key_prefix: String,
  #[serde(default)]
  failure_mode_deny: bool,
  #[serde(default = "default_workers")]
  workers: usize,
}

fn new_http_filter_config_fn<EC: EnvoyHttpFilterConfig, EHF: EnvoyHttpFilter>(
  _envoy_filter_config: &mut EC,
  name: &str,
  config: &[u8],
) -> Option<Box<dyn HttpFilterConfig<EHF>>> {
  if name != FILTER_NAME {
    envoy_log_error!("unknown filter name {name}; this module provides '{FILTER_NAME}'");
    return None;
  }
  let cfg: Config = match serde_json::from_slice(config) {
    Ok(c) => c,
    Err(e) => {
      envoy_log_error!("{FILTER_NAME}: invalid config: {e}");
      return None;
    }
  };
  if cfg.unit_seconds == 0 || cfg.workers == 0 {
    envoy_log_error!("{FILTER_NAME}: unit_seconds and workers must be > 0");
    return None;
  }
  envoy_log_info!("{FILTER_NAME}: loaded config {cfg:?}");
  Some(Box::new(RateLimitConfig::new(cfg)))
}

/// A counter increment for one request, executed on a worker thread.
struct Job {
  key: String,
  ttl: u64,
  scheduler: Box<dyn EnvoyHttpFilterScheduler>,
}

/// Shared per filter config (one per EnvoyExtensionPolicy entry): the config
/// plus a small pool of Redis worker threads fed through a channel.
struct RateLimitConfig {
  cfg: Arc<Config>,
  tx: Mutex<Option<mpsc::Sender<Job>>>,
  workers: Mutex<Vec<JoinHandle<()>>>,
}

impl RateLimitConfig {
  fn new(cfg: Config) -> Self {
    let cfg = Arc::new(cfg);
    let (tx, rx) = mpsc::channel::<Job>();
    let rx = Arc::new(Mutex::new(rx));
    let workers = (0..cfg.workers)
      .map(|i| {
        let rx = Arc::clone(&rx);
        let url = cfg.redis_url.clone();
        std::thread::Builder::new()
          .name(format!("redis-rl-{i}"))
          .spawn(move || redis_worker(url, rx))
          .expect("spawn redis worker")
      })
      .collect();
    Self {
      cfg,
      tx: Mutex::new(Some(tx)),
      workers: Mutex::new(workers),
    }
  }
}

impl Drop for RateLimitConfig {
  /// Close the channel and join the workers so no thread can commit an event
  /// after Envoy tears the worker dispatchers down.
  fn drop(&mut self) {
    self.tx.lock().unwrap().take();
    for h in self.workers.lock().unwrap().drain(..) {
      let _ = h.join();
    }
  }
}

/// Worker loop: one Redis connection per thread, reconnecting after errors.
fn redis_worker(url: String, rx: Arc<Mutex<mpsc::Receiver<Job>>>) {
  let client = redis::Client::open(url.as_str()).ok();
  let mut conn: Option<redis::Connection> = None;
  loop {
    let job = match rx.lock().unwrap().recv() {
      Ok(j) => j,
      Err(_) => return, // channel closed: config dropped
    };
    // Two attempts: a pooled connection can be stale (e.g. Redis restarted),
    // so on error reconnect once before giving up on this request.
    let mut result = Err(redis::RedisError::from((redis::ErrorKind::IoError, "not attempted")));
    for _attempt in 0..2 {
      if conn.is_none() {
        conn = client.as_ref().and_then(|c| {
          let conn = c.get_connection_with_timeout(Duration::from_millis(500)).ok()?;
          let _ = conn.set_read_timeout(Some(Duration::from_millis(200)));
          let _ = conn.set_write_timeout(Some(Duration::from_millis(200)));
          Some(conn)
        });
      }
      result = match conn.as_mut() {
        Some(c) => redis::pipe()
          .atomic()
          .incr(&job.key, 1u64)
          .expire(&job.key, job.ttl as i64)
          .ignore()
          .query::<(u64,)>(c)
          .map(|(n,)| n),
        None => Err(redis::RedisError::from((
          redis::ErrorKind::IoError,
          "redis connection unavailable",
        ))),
      };
      if result.is_ok() {
        break;
      }
      conn = None;
    }
    match result {
      Ok(count) => job.scheduler.commit(count.min(REDIS_ERROR - 1)),
      Err(e) => {
        envoy_log_warn!("{FILTER_NAME}: redis error: {e}");
        job.scheduler.commit(REDIS_ERROR);
      }
    }
  }
}

impl<EHF: EnvoyHttpFilter> HttpFilterConfig<EHF> for RateLimitConfig {
  fn new_http_filter(&self, _envoy: &mut EHF) -> Box<dyn HttpFilter<EHF>> {
    Box::new(RateLimitFilter {
      cfg: Arc::clone(&self.cfg),
      tx: self.tx.lock().unwrap().clone(),
      count: Cell::new(0),
      reset_in: Cell::new(0),
    })
  }
}

/// Per-request filter instance.
struct RateLimitFilter {
  cfg: Arc<Config>,
  tx: Option<mpsc::Sender<Job>>,
  /// Counter value returned by Redis for this request (0 = not counted).
  count: Cell<u64>,
  /// Seconds until the current window resets.
  reset_in: Cell<u64>,
}

impl RateLimitFilter {
  /// Client identity: the configured header if present, otherwise the client IP.
  fn client_key<EHF: EnvoyHttpFilter>(&self, envoy: &EHF) -> String {
    if let Some(h) = &self.cfg.key_header {
      if let Some(v) = envoy.get_request_header_value(h) {
        let v = String::from_utf8_lossy(v.as_slice()).trim().to_string();
        if !v.is_empty() {
          return format!("{h}={v}");
        }
      }
    }
    let addr = envoy
      .get_attribute_string(abi::envoy_dynamic_module_type_attribute_id::SourceAddress)
      .map(|b| String::from_utf8_lossy(b.as_slice()).to_string())
      .unwrap_or_else(|| "unknown".to_string());
    // "ip:port" or "[v6]:port" -> ip
    let ip = match addr.rfind(':') {
      Some(i) if !addr.ends_with(']') => addr[..i].trim_matches(|c| c == '[' || c == ']').to_string(),
      _ => addr,
    };
    format!("ip={ip}")
  }

  fn limit_headers(&self, remaining: u64) -> [(String, String); 3] {
    [
      ("x-ratelimit-limit".into(), self.cfg.requests_per_unit.to_string()),
      ("x-ratelimit-remaining".into(), remaining.to_string()),
      ("x-ratelimit-reset".into(), self.reset_in.get().to_string()),
    ]
  }
}

impl<EHF: EnvoyHttpFilter> HttpFilter<EHF> for RateLimitFilter {
  fn on_request_headers(
    &self,
    envoy: &mut EHF,
    _end_of_stream: bool,
  ) -> abi::envoy_dynamic_module_type_on_http_filter_request_headers_status {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_secs();
    let unit = self.cfg.unit_seconds;
    let window = now / unit;
    self.reset_in.set(unit - now % unit);
    let key = format!("{}:{}:{}", self.cfg.key_prefix, self.client_key(envoy), window);

    let job = Job {
      key,
      ttl: unit,
      scheduler: Box::new(envoy.new_scheduler()),
    };
    match self.tx.as_ref().map(|tx| tx.send(job)) {
      Some(Ok(())) => abi::envoy_dynamic_module_type_on_http_filter_request_headers_status::StopIteration,
      _ => {
        envoy_log_warn!("{FILTER_NAME}: worker pool unavailable");
        abi::envoy_dynamic_module_type_on_http_filter_request_headers_status::Continue
      }
    }
  }

  fn on_scheduled(&self, envoy: &mut EHF, event_id: u64) {
    if event_id == REDIS_ERROR {
      if self.cfg.failure_mode_deny {
        envoy.send_response(
          503,
          &[("content-type", b"text/plain")],
          Some(b"rate limit service unavailable\n"),
          Some("redis_ratelimit_unavailable"),
        );
      } else {
        envoy.continue_decoding(); // fail open
      }
      return;
    }

    self.count.set(event_id);
    let limit = self.cfg.requests_per_unit;
    if event_id > limit {
      let h = self.limit_headers(0);
      let retry_after = self.reset_in.get().to_string();
      let headers: Vec<(&str, &[u8])> = h
        .iter()
        .map(|(k, v)| (k.as_str(), v.as_bytes()))
        .chain([
          ("retry-after", retry_after.as_bytes()),
          ("content-type", b"text/plain".as_slice()),
        ])
        .collect();
      envoy.send_response(
        429,
        &headers,
        Some(b"rate limited by redis-ratelimit dynamic module\n"),
        Some("redis_ratelimit_over_limit"),
      );
    } else {
      envoy.continue_decoding();
    }
  }

  fn on_response_headers(
    &self,
    envoy: &mut EHF,
    _end_of_stream: bool,
  ) -> abi::envoy_dynamic_module_type_on_http_filter_response_headers_status {
    let count = self.count.get();
    let limit = self.cfg.requests_per_unit;
    if count > 0 && count <= limit {
      for (k, v) in self.limit_headers(limit - count) {
        envoy.set_response_header(&k, v.as_bytes());
      }
    }
    abi::envoy_dynamic_module_type_on_http_filter_response_headers_status::Continue
  }
}
