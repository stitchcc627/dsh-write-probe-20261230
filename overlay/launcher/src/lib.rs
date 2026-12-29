//! PocketFish Lab on-device launcher (需求 #18).
//!
//! 自研实现，协议层复用 MIT 许可的 `idevice` Rust 库（jkcoxson/idevice，
//! 固定 rev），不含 Poki 的 AGPL 代码。流程：
//!   1. 经本机回环（10.7.0.1，LocalDevVPN 类 packet tunnel 路由）连接
//!      remotepairing 服务，RemotePairing 配对/验证（配对记录持久化）；
//!   2. TLS-PSK CDTunnel + RSD 握手，得到开发者服务目录；
//!   3. 经 RSD 的 mobile_image_mounter 挂载 Personalized DDI
//!      （已挂载则跳过；manifest 缺失时走 Apple TSS 个性化）；
//!   4. 经 testmanagerd（XCUITestService）拉起 Runner，WDA 就绪后
//!      把设备侧 8100/8200 转发到 127.0.0.1 同端口；
//!   5. 健康检查与保活：Runner 掉线自动重连隧道并重新拉起（退避）。
//!
//! C ABI 供 Swift 调用：pf_launcher_start(config_json, callback, ctx) /
//! pf_launcher_stop() / pf_launcher_status_json()。状态以 JSON 事件回调：
//! {"stage":"pairing|tunnel|ddi|launching|ready|reconnecting|failed|stopped",
//!  "detail":"...","paired":bool,"ddi_mounted":bool,"runner_ready":bool}
//!
//! 未验证边界：真机链路（iOS 27 + 免费开发签名）尚未实测；lockdown
//! 会话需要 lockdown 配对文件时由 config.lockdown_pairing_path 提供，
//! 缺失时以 RSD trusted lockdown 尝试并把失败原因如实上报。

use std::ffi::{CStr, CString};
use std::net::{IpAddr, SocketAddr};
use std::os::raw::{c_char, c_void};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use idevice::provider::IdeviceProvider;
use idevice::remote_pairing::{connect_tls_psk_tunnel_native, RemotePairingClient, RpPairingFile, RpPairingSocket};
use idevice::rsd::RsdHandshake;
use idevice::services::dvt::xctest::{TestConfig, XCUITestService};
use idevice::services::installation_proxy::InstallationProxyClient;
use idevice::services::mobile_image_mounter::ImageMounter;
use idevice::{Idevice, IdeviceError, IdeviceService, RsdService};
use serde::Deserialize;

#[derive(Debug, Clone, Deserialize)]
pub struct LauncherConfig {
    /// remotepairing 服务地址（本机回环默认 10.7.0.1）。
    #[serde(default = "default_host")]
    pub host: String,
    /// remotepairing 服务端口（Bonjour _remotepairing._tcp 公布；回环常用 49152）。
    #[serde(default = "default_pairing_port")]
    pub pairing_port: u16,
    /// 本机呈现给设备的主机名。
    #[serde(default = "default_hostname")]
    pub hostname: String,
    /// RemotePairing 配对记录路径（不存在则生成并在配对后写回）。
    pub rp_pairing_path: String,
    /// 可选 lockdown 配对文件（.mobiledevicepairing / pairing.plist）。
    #[serde(default)]
    pub lockdown_pairing_path: Option<String>,
    /// DDI 三件套路径（Swift 侧下载/缓存后传入）。
    #[serde(default)]
    pub ddi_image_path: Option<String>,
    #[serde(default)]
    pub ddi_trustcache_path: Option<String>,
    #[serde(default)]
    pub ddi_build_manifest_path: Option<String>,
    /// 设备 ECID（unique_chip_id），DDI 个性化需要；0 表示未知（尝试从标识查询）。
    #[serde(default)]
    pub unique_chip_id: u64,
    /// Runner bundle id（签名后实际 id）。
    pub runner_bundle_id: String,
    /// 转发到 127.0.0.1 的设备侧端口（WDA 8100 / 自定义 8200）。
    #[serde(default = "default_forward_ports")]
    pub forward_ports: Vec<u16>,
    /// 保活：Runner 掉线后自动重连拉起。
    #[serde(default = "default_true")]
    pub keep_alive: bool,
}

fn default_host() -> String { "10.7.0.1".into() }
fn default_pairing_port() -> u16 { 49152 }
fn default_hostname() -> String { "PocketFishLab".into() }
fn default_forward_ports() -> Vec<u16> { vec![8100, 8200] }
fn default_true() -> bool { true }

type EventCallback = extern "C" fn(*const c_char, *mut c_void);

struct Shared {
    status_json: Mutex<String>,
    stop: AtomicBool,
    callback: Mutex<Option<(EventCallback, usize)>>,
}

static SHARED: Mutex<Option<Arc<Shared>>> = Mutex::new(None);

fn emit(shared: &Arc<Shared>, stage: &str, detail: &str, paired: bool, ddi: bool, ready: bool) {
    let json = serde_json::json!({
        "stage": stage, "detail": detail,
        "paired": paired, "ddi_mounted": ddi, "runner_ready": ready,
    }).to_string();
    *shared.status_json.lock().unwrap() = json.clone();
    if let Some((cb, ctx)) = *shared.callback.lock().unwrap() {
        if let Ok(c) = CString::new(json) {
            cb(c.as_ptr(), ctx as *mut c_void);
        }
    }
}

/// IdeviceProvider over the RemotePairing CDTunnel: lockdown connections are
/// mapped to the RSD `com.apple.mobile.lockdown.remote.trusted` service,
/// every other port is dialed through the tunnel's userspace TCP stack.
#[derive(Debug)]
struct TunnelProvider {
    handle: Arc<tokio::sync::Mutex<idevice::tcp::handle::AdapterHandle>>,
    lockdown_rsd_port: Option<u16>,
    lockdown_pairing: Option<idevice::pairing_file::PairingFile>,
    label: String,
}

impl IdeviceProvider for TunnelProvider {
    fn connect(&self, port: u16) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Idevice, IdeviceError>> + Send>> {
        // Clone the adapter handle via a fresh connect future: AdapterHandle
        // is not Clone, so serialize connects through the mutex by moving a
        // raw pointer-free approach: we instead open the stream here using
        // block_on-free async lock.
        let label = self.label.clone();
        let lockdown_port = self.lockdown_rsd_port;
        let handle = self.handle.clone();
        Box::pin(async move {
            let target = if port == 62078 { lockdown_port.unwrap_or(port) } else { port };
            let mut handle = handle.lock().await;
            let stream = handle.connect(target).await
                .map_err(|e| IdeviceError::InternalError(format!("tunnel connect {target}: {e}")))?;
            let mut dev = Idevice::new(Box::new(stream), label);
            if port == 62078 && lockdown_port.is_some() {
                dev.rsd_checkin().await?;
            }
            Ok(dev)
        })
    }
    fn label(&self) -> &str { &self.label }
    fn get_pairing_file(&self) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<idevice::pairing_file::PairingFile, IdeviceError>> + Send>> {
        let pf = self.lockdown_pairing.clone();
        Box::pin(async move {
            pf.ok_or_else(|| IdeviceError::InternalError(
                "缺少 lockdown 配对文件：请在向导导入 pairing 文件（SideStore/iLoader/idevice_pair 生成），或先用电脑 Xcode 配对一次".into()))
        })
    }
}

async fn establish_tunnel(cfg: &LauncherConfig, shared: &Arc<Shared>)
    -> Result<(idevice::tcp::handle::AdapterHandle, RsdHandshake), String>
{
    let ip: IpAddr = cfg.host.parse().map_err(|e| format!("host 解析失败 {}: {e}", cfg.host))?;
    let addr = SocketAddr::new(ip, cfg.pairing_port);
    emit(shared, "pairing", &format!("连接 remotepairing {addr}（需 LocalDevVPN 类回环已开启、Wi-Fi 打开）"), false, false, false);
    let stream = tokio::time::timeout(Duration::from_secs(15), tokio::net::TcpStream::connect(addr))
        .await.map_err(|_| "连接 remotepairing 超时：确认回环 VPN 已连接、开发者模式已开".to_string())?
        .map_err(|e| format!("连接 remotepairing 失败: {e}"))?;

    let pairing_path = PathBuf::from(&cfg.rp_pairing_path);
    let mut rpf = match RpPairingFile::read_from_file(&pairing_path).await {
        Ok(f) => f,
        Err(_) => RpPairingFile::generate(&cfg.hostname),
    };
    let conn = RpPairingSocket::new(stream);
    let mut rpc = RemotePairingClient::new(conn, &cfg.hostname);
    rpc.connect(&mut rpf, async || "000000".to_string()).await
        .map_err(|e| format!("RemotePairing 配对/验证失败: {e}（首次配对请在设备上点信任；配对记录损坏可在向导重置）"))?;
    // Persist (possibly freshly paired) record.
    if let Some(parent) = pairing_path.parent() { let _ = tokio::fs::create_dir_all(parent).await; }
    rpf.write_to_file(&pairing_path).await
        .map_err(|e| format!("配对记录写回失败: {e}"))?;
    emit(shared, "tunnel", "配对有效，建立 TLS-PSK 隧道", true, false, false);

    let tunnel_port = rpc.create_tcp_listener().await
        .map_err(|e| format!("create_tcp_listener 失败: {e}"))?;
    let tunnel_addr = SocketAddr::new(ip, tunnel_port);
    let tunnel_stream = tokio::time::timeout(Duration::from_secs(15), tokio::net::TcpStream::connect(tunnel_addr))
        .await.map_err(|_| "隧道端口连接超时".to_string())?
        .map_err(|e| format!("隧道端口连接失败: {e}"))?;
    let tunnel = connect_tls_psk_tunnel_native(tunnel_stream, rpc.encryption_key()).await
        .map_err(|e| format!("TLS-PSK/CDTunnel 握手失败: {e:?}"))?;
    let client_ip: IpAddr = tunnel.info.client_address.parse().map_err(|e| format!("client ip: {e}"))?;
    let server_ip: IpAddr = tunnel.info.server_address.parse().map_err(|e| format!("server ip: {e}"))?;
    let rsd_port = tunnel.info.server_rsd_port;
    let raw = tunnel.into_inner();
    let adapter = idevice::tcp::adapter::Adapter::new(Box::new(raw), client_ip, server_ip);
    let mut handle = adapter.to_async_handle();
    let rsd_stream = handle.connect(rsd_port).await
        .map_err(|e| format!("RSD 连接失败: {e}"))?;
    let handshake = RsdHandshake::new(rsd_stream).await
        .map_err(|e| format!("RSD 握手失败: {e:?}"))?;
    emit(shared, "tunnel", &format!("隧道就绪，RSD 公布 {} 个服务", handshake.services.len()), true, false, false);
    Ok((handle, handshake))
}

async fn mount_ddi(cfg: &LauncherConfig, handle: &mut idevice::tcp::handle::AdapterHandle,
                   handshake: &mut RsdHandshake, shared: &Arc<Shared>) -> Result<bool, String> {
    let mut mounter = ImageMounter::connect_rsd(handle, handshake).await
        .map_err(|e| format!("连接 image mounter 失败: {e:?}"))?;
    if let Ok(devices) = mounter.copy_devices().await {
        if !devices.is_empty() {
            emit(shared, "ddi", "DDI 已挂载，跳过", true, true, false);
            return Ok(true);
        }
    }
    let (Some(img), Some(tc), Some(bm)) = (&cfg.ddi_image_path, &cfg.ddi_trustcache_path, &cfg.ddi_build_manifest_path)
    else {
        return Err("DDI 未挂载且本地无 DDI 文件：请在向导点「下载 DDI」后重试（约 100MB，缓存复用）".into());
    };
    emit(shared, "ddi", "挂载 Personalized DDI（上传镜像中）", true, false, false);
    let image = tokio::fs::read(img).await.map_err(|e| format!("读 DDI 镜像失败: {e}"))?;
    let trust_cache = tokio::fs::read(tc).await.map_err(|e| format!("读 trustcache 失败: {e}"))?;
    let build_manifest = tokio::fs::read(bm).await.map_err(|e| format!("读 BuildManifest 失败: {e}"))?;
    mounter.mount_personalized_rsd(handle, handshake, image, trust_cache, &build_manifest, None, cfg.unique_chip_id)
        .await.map_err(|e| format!("DDI 挂载失败: {e:?}（确认 DDI 与 iOS 版本匹配、开发者模式已开、重启后需重挂）"))?;
    emit(shared, "ddi", "DDI 挂载成功", true, true, false);
    Ok(true)
}

async fn forward_port(provider: Arc<TunnelProvider>, port: u16, shared: Arc<Shared>) {
    let listener = match tokio::net::TcpListener::bind(("127.0.0.1", port)).await {
        Ok(l) => l,
        Err(e) => { emit(&shared, "ready", &format!("127.0.0.1:{port} 转发监听失败: {e}"), true, true, true); return; }
    };
    loop {
        if shared.stop.load(Ordering::Relaxed) { return; }
        let (mut local, _) = match listener.accept().await { Ok(v) => v, Err(_) => continue };
        let provider = provider.clone();
        tokio::spawn(async move {
            let mut handle = provider.handle.lock().await;
            if let Ok(mut socket) = handle.connect(port).await {
                drop(handle);
                let _ = tokio::io::copy_bidirectional(&mut local, &mut socket).await;
            }
        });
    }
}

async fn run_once(cfg: &LauncherConfig, shared: &Arc<Shared>) -> Result<(), String> {
    let (mut handle, mut handshake) = establish_tunnel(cfg, shared).await?;
    mount_ddi(cfg, &mut handle, &mut handshake, shared).await?;

    let lockdown_pairing = match &cfg.lockdown_pairing_path {
        Some(p) => Some(idevice::pairing_file::PairingFile::read_from_file(p)
            .map_err(|e| format!("lockdown 配对文件读取失败: {e:?}"))?),
        None => None,
    };
    let lockdown_rsd_port = handshake.services
        .get("com.apple.mobile.lockdown.remote.trusted").map(|s| s.port);
    let provider = Arc::new(TunnelProvider {
        handle: Arc::new(tokio::sync::Mutex::new(handle)),
        lockdown_rsd_port,
        lockdown_pairing,
        label: "PocketFishLab".into(),
    });

    emit(shared, "launching", &format!("经 testmanagerd 拉起 Runner {}", cfg.runner_bundle_id), true, true, false);
    // TestConfig from installation_proxy over the tunnel.
    let test_cfg = {
        let mut ip = InstallationProxyClient::connect(&*provider).await
            .map_err(|e| format!("installation_proxy 连接失败: {e:?}"))?;
        let mut c = TestConfig::from_installation_proxy(&mut ip, &cfg.runner_bundle_id, None).await
            .map_err(|e| format!("找不到 Runner（{}）: {e:?}（确认 Runner IPA 已同证书安装、bundle id 填签名后实际值）", cfg.runner_bundle_id))?;
        let mut env = plist::Dictionary::new();
        env.insert("USE_PORT".into(), plist::Value::String("8100".into()));
        env.insert("MJPEG_SERVER_PORT".into(), plist::Value::String("9100".into()));
        c.runner_env = Some(env);
        c
    };

    let svc = XCUITestService::new(provider.clone() as Arc<dyn IdeviceProvider>);
    let handle = svc.run_until_wda_ready_with_bridge(test_cfg, Duration::from_secs(60)).await
        .map_err(|e| format!("Runner 拉起/WDA 就绪失败: {e:?}（确认开发者模式、DDI 已挂、Runner 与主 App 同团队签名）"))?;
    let endpoints = handle.bridge().endpoints();
    emit(shared, "ready",
         &format!("Runner 就绪，WDA {}；冷启动首点请等 ≥2.8 秒或先读屏", endpoints.wda_url),
         true, true, true);

    for port in &cfg.forward_ports {
        tokio::spawn(forward_port(provider.clone(), *port, shared.clone()));
    }
    // Keep the XCUITest session alive until stop or runner exit.
    tokio::select! {
        r = handle.wait() => r.map_err(|e| format!("Runner 会话结束: {e:?}")),
        _ = async { while !shared.stop.load(Ordering::Relaxed) { tokio::time::sleep(Duration::from_millis(500)).await; } } => Ok(()),
    }
}

async fn supervisor(cfg: LauncherConfig, shared: Arc<Shared>) {
    let mut backoff = 2u64;
    loop {
        if shared.stop.load(Ordering::Relaxed) { break; }
        match run_once(&cfg, &shared).await {
            Ok(()) => break,
            Err(e) => {
                if !cfg.keep_alive || shared.stop.load(Ordering::Relaxed) {
                    emit(&shared, "failed", &e, false, false, false);
                    break;
                }
                emit(&shared, "reconnecting", &format!("{e}；{backoff} 秒后自动重连保活"), false, false, false);
                tokio::time::sleep(Duration::from_secs(backoff)).await;
                backoff = (backoff * 2).min(30);
            }
        }
    }
    emit(&shared, "stopped", "launcher 已停止", false, false, false);
}

/// Start the launcher. Returns 0 on accept, -1 on bad config.
/// # Safety: config_json must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn pf_launcher_start(config_json: *const c_char, callback: Option<EventCallback>, ctx: *mut c_void) -> i32 {
    if config_json.is_null() { return -1; }
    let text = match CStr::from_ptr(config_json).to_str() { Ok(t) => t.to_owned(), Err(_) => return -1 };
    let cfg: LauncherConfig = match serde_json::from_str(&text) { Ok(c) => c, Err(_) => return -1 };
    let shared = Arc::new(Shared {
        status_json: Mutex::new("{}".into()),
        stop: AtomicBool::new(false),
        callback: Mutex::new(callback.map(|cb| (cb, ctx as usize))),
    });
    *SHARED.lock().unwrap() = Some(shared.clone());
    std::thread::spawn(move || {
        let rt = tokio::runtime::Builder::new_multi_thread().enable_all().build()
            .expect("tokio runtime");
        rt.block_on(supervisor(cfg, shared));
    });
    0
}

#[no_mangle]
pub extern "C" fn pf_launcher_stop() {
    if let Some(shared) = SHARED.lock().unwrap().as_ref() {
        shared.stop.store(true, Ordering::Relaxed);
    }
}

/// Latest status JSON; free with pf_launcher_free_string.
#[no_mangle]
pub extern "C" fn pf_launcher_status_json() -> *mut c_char {
    let text = SHARED.lock().unwrap().as_ref()
        .map(|s| s.status_json.lock().unwrap().clone())
        .unwrap_or_else(|| "{}".into());
    CString::new(text).map(|c| c.into_raw()).unwrap_or(std::ptr::null_mut())
}

/// # Safety: ptr must come from pf_launcher_status_json.
#[no_mangle]
pub unsafe extern "C" fn pf_launcher_free_string(ptr: *mut c_char) {
    if !ptr.is_null() { drop(CString::from_raw(ptr)); }
}
