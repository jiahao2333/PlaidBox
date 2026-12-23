//! Step 2: Pure-Rust Tesla INFOZ Bluetooth & Wireless CarPlay topology manager.
//!
//! Safety guarantee: NEVER stops, kills, or modifies Tesla's OEM `/usr/bin/btd`.
//! On TCU vehicles (`qca-tcu`), Tesla OEM Bluetooth runs over userspace `TCP:modem:2390`
//! and leaves Linux kernel `AF_BLUETOOTH` / `hci*` unused. When an external UART/CDC-ACM
//! H4 Bluetooth adapter (or native `hci0` on BlueZ cars) is present, this module safely
//! manages an isolated `bluetoothd` instance and implements `cars_platform::Bluetooth` in
//! 100% pure Rust (`zbus` D-Bus + raw kernel `AF_BLUETOOTH` `BTPROTO_RFCOMM`) with ZERO
//! `libdbus-1.so` C linkage.

use std::collections::HashMap;
use std::fs;
use std::io;
use std::net::IpAddr;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use cars_platform::{Bluetooth, PairedDevice, PairingObserver, PairingPrompt, RfcommLink};
use parking_lot::Mutex;
use serde::Serialize;
use uuid::Uuid;
use zbus::zvariant::OwnedValue;

const AF_BLUETOOTH: libc::c_int = 31;
const BTPROTO_L2CAP: libc::c_int = 0;
const BTPROTO_HCI: libc::c_int = 1;
const BTPROTO_RFCOMM: libc::c_int = 3;
const HCIDEVUP: libc::Ioctl = 0x4004_48c9u32 as libc::Ioctl;

static VHCI_RUNNING: AtomicBool = AtomicBool::new(false);

#[repr(C)]
#[derive(Clone, Copy)]
struct BdAddr {
    b: [u8; 6],
}

#[repr(C)]
struct SockAddrRc {
    rc_family: libc::sa_family_t,
    rc_bdaddr: BdAddr,
    rc_channel: u8,
}

#[repr(C)]
struct SockAddrL2 {
    l2_family: libc::sa_family_t,
    l2_psm: u16,
    l2_bdaddr: BdAddr,
    l2_cid: u16,
    l2_bdaddr_type: u8,
}

#[derive(Clone, Debug, Serialize)]
pub struct TeslaWirelessProbe {
    pub tesla_bt_type: String,
    pub oem_btd_running: bool,
    pub bluez_dbus_ready: bool,
    pub vhci_available: bool,
    pub hci_adapters: Vec<String>,
    pub usb_bt_dongles: Vec<String>,
    pub serial_bt_ttys: Vec<String>,
    pub wlan_iface: Option<String>,
    pub wlan_ip: Option<String>,
    pub wlan_ssid: Option<String>,
    pub wlan_has_saved_passphrase: bool,
    pub summary_zh: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct BtDeviceInfo {
    pub address: String,
    pub name: String,
    pub paired: bool,
    pub connected: bool,
    pub rssi: Option<i16>,
}

pub fn probe_tesla_wireless() -> TeslaWirelessProbe {
    let tesla_bt_type = Command::new("/usr/bin/bt-type")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_owned());

    let oem_btd_running = fs::read_dir("/proc")
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| {
            fs::read_to_string(e.path().join("comm"))
                .map(|c| c.trim() == "btd")
                .unwrap_or(false)
        });

    let mut hci_adapters = Vec::new();
    if let Ok(rd) = fs::read_dir("/sys/class/bluetooth") {
        for e in rd.flatten() {
            if let Some(name) = e.file_name().to_str() {
                if name.starts_with("hci") {
                    hci_adapters.push(name.to_owned());
                }
            }
        }
    }
    hci_adapters.sort();

    let mut serial_bt_ttys = Vec::new();
    if let Ok(rd) = fs::read_dir("/dev") {
        for e in rd.flatten() {
            if let Some(name) = e.file_name().to_str() {
                if name.starts_with("ttyACM") || name.starts_with("ttyUSB") {
                    serial_bt_ttys.push(format!("/dev/{name}"));
                }
            }
        }
    }
    serial_bt_ttys.sort();

    let (wlan_iface, wlan_ip) = detect_wlan_interface();
    let wlan_ssid = wlan_iface.as_deref().and_then(detect_wlan_ssid);
    let wlan_has_saved_passphrase = wlan_ssid
        .as_deref()
        .and_then(read_connman_wifi_credentials)
        .is_some_and(|(pw, _)| !pw.is_empty());
    let bluez_dbus_ready = check_bluez_dbus_sync();
    let vhci_available = Path::new("/dev/vhci").exists();
    let usb_bt_dongles = detect_usb_bt_dongles();

    let summary_zh = if bluez_dbus_ready && !hci_adapters.is_empty() {
        format!(
            "无线蓝牙引导已就绪：内核 {} + BlueZ 在线（完全隔离，不干扰原车 {} 电话钥匙与音响）",
            hci_adapters.join(","),
            tesla_bt_type
        )
    } else if !hci_adapters.is_empty() {
        format!(
            "检测到内核蓝牙 ({})，点击「启动隔离蓝牙引导」即可激活无线 CarPlay（不干扰原车 {} 蓝牙）",
            hci_adapters.join(","),
            tesla_bt_type
        )
    } else if !usb_bt_dongles.is_empty() && vhci_available {
        format!(
            "检测到免驱 USB 蓝牙接收器 ({})，内置 /dev/vhci 桥接可用，点击「启动隔离蓝牙引导」即可开启无线 CarPlay",
            usb_bt_dongles.join(",")
        )
    } else if !serial_bt_ttys.is_empty() {
        format!(
            "检测到串口外设 ({})，可尝试挂载 H4 蓝牙引导；或使用局域网桥接模式",
            serial_bt_ttys.join(",")
        )
    } else {
        format!(
            "原车蓝牙 ({}) 专供电话钥匙与原车通话；苹果无线 CarPlay 需蓝牙 RFCOMM 握手（手套箱插 ¥15 CSR8510 免驱 USB 蓝牙接收器即可由内置 /dev/vhci 自动激活无线，或使用局域网桥接）",
            tesla_bt_type
        )
    };

    TeslaWirelessProbe {
        tesla_bt_type,
        oem_btd_running,
        bluez_dbus_ready,
        vhci_available,
        hci_adapters,
        usb_bt_dongles,
        serial_bt_ttys,
        wlan_iface,
        wlan_ip,
        wlan_ssid,
        wlan_has_saved_passphrase,
        summary_zh,
    }
}

fn read_usb_sys_attr(dir: &Path, name: &str) -> String {
    fs::read_to_string(dir.join(name))
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default()
}

fn detect_usb_bt_dongles() -> Vec<String> {
    let Ok(rd) = fs::read_dir("/sys/bus/usb/devices") else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in rd.flatten() {
        let fname = entry.file_name().to_string_lossy().to_string();
        if !fname.as_bytes().first().is_some_and(|b| b.is_ascii_digit()) || fname.contains(':') {
            continue;
        }
        let p = entry.path();
        let vid = read_usb_sys_attr(&p, "idVendor");
        let pid = read_usb_sys_attr(&p, "idProduct");
        if vid.is_empty() || pid.is_empty() {
            continue;
        }
        if vid == "05ac" || (vid == "064b" && pid == "0007") || vid == "2c7c" || vid == "1d6b" {
            continue;
        }
        let dev_cls = read_usb_sys_attr(&p, "bDeviceClass");
        let mut is_bt = dev_cls == "e0";
        if !is_bt {
            if let Ok(sub) = fs::read_dir(&p) {
                for se in sub.flatten() {
                    let sname = se.file_name().to_string_lossy().to_string();
                    if sname.starts_with(&fname) && sname.contains(':') {
                        let sp = se.path();
                        if read_usb_sys_attr(&sp, "bInterfaceClass") == "e0"
                            && read_usb_sys_attr(&sp, "bInterfaceSubClass") == "01"
                            && read_usb_sys_attr(&sp, "bInterfaceProtocol") == "01"
                        {
                            is_bt = true;
                            break;
                        }
                    }
                }
            }
        }
        if is_bt {
            let busnum = read_usb_sys_attr(&p, "busnum");
            let devnum = read_usb_sys_attr(&p, "devnum");
            let key = if !busnum.is_empty() && !devnum.is_empty() {
                format!("{busnum}:{devnum}")
            } else {
                fname
            };
            out.push(format!("{vid}:{pid} ({key})"));
        }
    }
    out.sort();
    out
}

/// Userspace USB Bluetooth HCI (`0xE0/0x01/0x01`, e.g. CSR8510 `0a12:0001`) -> Linux `/dev/vhci` bridge.
/// Works on Tesla INFOZ OEM kernels where `hci_vhci.ko` is built-in without `btusb.ko`.
pub fn ensure_usb_vhci_bridge() -> Result<String, String> {
    if !Path::new("/dev/vhci").exists() {
        return Err("内核未提供 /dev/vhci".to_owned());
    }
    if VHCI_RUNNING.load(Ordering::Acquire) {
        return Ok("USB-BT /dev/vhci 桥接运行中".to_owned());
    }
    let host = cars_platform::usb_host().map_err(|e| format!("无法初始化 USB 主机: {e}"))?;
    let devs = host.devices().map_err(|e| format!("枚举 USB 设备失败: {e}"))?;

    let mut chosen = None;
    for d in devs {
        if d.vendor_id == 0x05ac
            || (d.vendor_id == 0x064b && d.product_id == 0x0007)
            || d.vendor_id == 0x2c7c
            || d.vendor_id == 0x1d6b
            || d.device_class == 0x09
        {
            continue;
        }
        let Ok(h) = host.open(&d) else { continue };
        let mut matched_if = None;
        if let Ok(cfgs) = h.configurations() {
            for c in cfgs {
                for iface in c.interfaces {
                    let is_hci = (iface.class == 0xe0 && iface.subclass == 0x01 && iface.protocol == 0x01)
                        || (d.device_class == 0xe0 && iface.number == 0 && iface.alternate_setting == 0);
                    if !is_hci {
                        continue;
                    }
                    let mut ep_evt = None;
                    let mut ep_acl_in = None;
                    let mut ep_acl_out = None;
                    for ep in iface.endpoints {
                        let xfer = ep.attributes & 0x03;
                        let is_in = (ep.address & 0x80) != 0;
                        if xfer == 0x03 && is_in && ep_evt.is_none() {
                            ep_evt = Some(ep.address);
                        } else if xfer == 0x02 && is_in && ep_acl_in.is_none() {
                            ep_acl_in = Some(ep.address);
                        } else if xfer == 0x02 && !is_in && ep_acl_out.is_none() {
                            ep_acl_out = Some(ep.address);
                        }
                    }
                    if let (Some(e), Some(bi), Some(bo)) = (ep_evt, ep_acl_in, ep_acl_out) {
                        matched_if = Some((iface.number, e, bi, bo));
                        break;
                    }
                }
                if matched_if.is_some() {
                    break;
                }
            }
        }
        if let Some((if_num, ep_evt, ep_acl_in, ep_acl_out)) = matched_if {
            chosen = Some((d, h, if_num, ep_evt, ep_acl_in, ep_acl_out));
            break;
        }
        h.close();
    }

    let Some((dinfo, dev, if_num, ep_evt, ep_acl_in, ep_acl_out)) = chosen else {
        return Err("未检测到标准 USB 蓝牙 HCI 接收器 (Class 0xE0/0x01/0x01)".to_owned());
    };

    let iface = dev
        .claim_interface(if_num)
        .map_err(|e| format!("占用 USB 蓝牙接口 #{if_num} 失败: {e}"))?;

    let vhci_path = b"/dev/vhci\0";
    let fd = unsafe { libc::open(vhci_path.as_ptr().cast(), libc::O_RDWR | libc::O_CLOEXEC) };
    if fd < 0 {
        iface.release();
        dev.close();
        return Err(format!("打开 /dev/vhci 失败: {}", io::Error::last_os_error()));
    }

    // Create HCI_PRIMARY virtual controller immediately
    let create_cmd = [0xffu8, 0x00u8];
    let wn = unsafe { libc::write(fd, create_cmd.as_ptr().cast(), create_cmd.len()) };
    if wn != 2 {
        let err = io::Error::last_os_error();
        unsafe { libc::close(fd) };
        iface.release();
        dev.close();
        return Err(format!("初始化 /dev/vhci 控制器失败: {err}"));
    }

    let stop = Arc::new(AtomicBool::new(false));
    VHCI_RUNNING.store(true, Ordering::Release);

    let stop_tx = stop.clone();
    let dev_tx = dev.clone();
    let iface_tx = iface.clone();
    let _ = std::thread::Builder::new().name("vhci-tx".to_owned()).spawn(move || {
        let mut buf = [0u8; 2048];
        while !stop_tx.load(Ordering::Acquire) {
            let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n <= 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                break;
            }
            let pkt = &buf[..(n as usize)];
            match pkt[0] {
                0xff => {
                    if pkt.len() >= 4 {
                        let idx = u16::from_le_bytes([pkt[2], pkt[3]]) as libc::c_int;
                        let hs = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_RAW | libc::SOCK_CLOEXEC, BTPROTO_HCI) };
                        if hs >= 0 {
                            let _ = unsafe { libc::ioctl(hs, HCIDEVUP, idx) };
                            unsafe { libc::close(hs) };
                        }
                    }
                }
                0x01 if pkt.len() > 1 => {
                    if dev_tx
                        .control_out(0x20, 0x00, 0, u16::from(if_num), &pkt[1..], 2000)
                        .is_err()
                    {
                        break;
                    }
                }
                0x02 if pkt.len() > 1 => {
                    if iface_tx.bulk_out(ep_acl_out, &pkt[1..], 2000).is_err() {
                        break;
                    }
                }
                _ => {}
            }
        }
        stop_tx.store(true, Ordering::Release);
        unsafe { libc::close(fd) };
        iface_tx.release();
        dev_tx.close();
        VHCI_RUNNING.store(false, Ordering::Release);
    });

    let stop_evt = stop.clone();
    let iface_evt = iface.clone();
    let _ = std::thread::Builder::new().name("vhci-evt".to_owned()).spawn(move || {
        while !stop_evt.load(Ordering::Acquire) {
            match iface_evt.interrupt_in(ep_evt, 260, 500) {
                Ok(Some(data)) if !data.is_empty() => {
                    let mut out = Vec::with_capacity(1 + data.len());
                    out.push(0x04);
                    out.extend_from_slice(&data);
                    let w = unsafe { libc::write(fd, out.as_ptr().cast(), out.len()) };
                    if w < 0 {
                        break;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        stop_evt.store(true, Ordering::Release);
    });

    let stop_acl = stop;
    let iface_acl = iface;
    let _ = std::thread::Builder::new().name("vhci-acl".to_owned()).spawn(move || {
        while !stop_acl.load(Ordering::Acquire) {
            match iface_acl.bulk_in(ep_acl_in, 1028, 500) {
                Ok(Some(data)) if !data.is_empty() => {
                    let mut out = Vec::with_capacity(1 + data.len());
                    out.push(0x02);
                    out.extend_from_slice(&data);
                    let w = unsafe { libc::write(fd, out.as_ptr().cast(), out.len()) };
                    if w < 0 {
                        break;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        stop_acl.store(true, Ordering::Release);
    });

    std::thread::sleep(Duration::from_millis(500));
    Ok(format!(
        "已通过 /dev/vhci 挂载 USB 蓝牙 {:04x}:{:04x}",
        dinfo.vendor_id, dinfo.product_id
    ))
}

pub fn detect_wlan_interface() -> (Option<String>, Option<String>) {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return (None, None);
    };
    let mut fallback: Option<(String, String)> = None;
    for iface in ifaces {
        if iface.is_loopback() {
            continue;
        }
        let IpAddr::V4(v4) = iface.ip() else { continue };
        if v4.is_link_local() {
            continue;
        }
        if iface.name.starts_with("wlan") || iface.name.starts_with("wl") {
            return (Some(iface.name), Some(v4.to_string()));
        }
        if fallback.is_none() && !iface.name.starts_with("zt") && !iface.name.starts_with("tailscale") {
            fallback = Some((iface.name, v4.to_string()));
        }
    }
    match fallback {
        Some((n, ip)) => (Some(n), Some(ip)),
        None => (None, None),
    }
}

fn detect_wlan_ssid(iface: &str) -> Option<String> {
    let out = Command::new("/usr/sbin/iw")
        .args(["dev", iface, "link"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let txt = String::from_utf8_lossy(&out.stdout);
    for line in txt.lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("SSID:") {
            let ssid = rest.trim();
            if !ssid.is_empty() {
                return Some(ssid.to_owned());
            }
        }
    }
    None
}

/// Reads the saved Wi-Fi passphrase and security mode for `ssid` from Tesla ConnMan
/// (`/var/lib/connman/wifi_*/settings`). Never logs or exposes the passphrase.
pub fn read_connman_wifi_credentials(ssid: &str) -> Option<(String, cars_iap2::Iap2WirelessSecurity)> {
    let ssid_trimmed = ssid.trim();
    if ssid_trimmed.is_empty() {
        return None;
    }
    let ssid_hex = hex::encode(ssid_trimmed.as_bytes());
    let rd = fs::read_dir("/var/lib/connman").ok()?;
    for entry in rd.flatten() {
        let dir_name = entry.file_name().to_string_lossy().to_string();
        if !dir_name.starts_with("wifi_") {
            continue;
        }
        let settings_path = entry.path().join("settings");
        let Ok(raw) = fs::read_to_string(&settings_path) else {
            continue;
        };
        let mut section_name = dir_name.clone();
        let mut matched = false;
        let mut passphrase: Option<String> = None;
        let mut security_str: Option<String> = None;

        let finalize = |sec_name: &str,
                        is_match: bool,
                        pw: &Option<String>,
                        sec: &Option<String>|
         -> Option<(String, cars_iap2::Iap2WirelessSecurity)> {
            if !is_match {
                return None;
            }
            let sec_lc = sec
                .as_deref()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            let dir_lc = sec_name.to_ascii_lowercase();
            if let Some(p) = pw.as_deref().filter(|s| !s.is_empty()) {
                let kind = if sec_lc.contains("sae")
                    || sec_lc.contains("wpa3")
                    || dir_lc.ends_with("_managed_sae")
                {
                    cars_iap2::Iap2WirelessSecurity::Wpa3Transition
                } else {
                    cars_iap2::Iap2WirelessSecurity::WpaWpa2
                };
                return Some((p.to_owned(), kind));
            }
            if sec_lc == "none" || dir_lc.ends_with("_managed_none") {
                return Some((String::new(), cars_iap2::Iap2WirelessSecurity::None));
            }
            None
        };

        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if trimmed.starts_with('[') && trimmed.ends_with(']') {
                if let Some(found) = finalize(&section_name, matched, &passphrase, &security_str) {
                    return Some(found);
                }
                section_name = trimmed[1..trimmed.len() - 1].to_owned();
                matched = false;
                passphrase = None;
                security_str = None;
                continue;
            }
            if let Some((k, v)) = trimmed.split_once('=') {
                let key = k.trim();
                let val = v.trim_end_matches(['\r', '\n']);
                match key {
                    "Name" if val == ssid_trimmed => matched = true,
                    "SSID" if val.trim().eq_ignore_ascii_case(&ssid_hex) => matched = true,
                    "Passphrase" => passphrase = Some(val.to_owned()),
                    "Security" => security_str = Some(val.to_owned()),
                    _ => {}
                }
            }
        }
        if let Some(found) = finalize(&section_name, matched, &passphrase, &security_str) {
            return Some(found);
        }
    }
    None
}

fn check_bluez_dbus_sync() -> bool {
    Path::new("/run/dbus/system_bus_socket").exists()
        && Command::new("/usr/bin/dbus-send")
            .args([
                "--system",
                "--dest=org.bluez",
                "--type=method_call",
                "--print-reply",
                "/",
                "org.freedesktop.DBus.Peer.Ping",
            ])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|s| s.success())
            .unwrap_or(false)
}

/// Safely attaches an optional UART H4 Bluetooth dongle (if specified) and launches
/// an isolated `bluetoothd` ONLY when a kernel `hci*` adapter exists and `org.bluez`
/// is not already running. NEVER stops `/usr/bin/btd`.
pub fn ensure_isolated_bluez(uart_tty: Option<&str>) -> Result<String, String> {
    if let Some(tty) = uart_tty {
        if !tty.is_empty() && Path::new(tty).exists() {
            let has_hci = fs::read_dir("/sys/class/bluetooth")
                .ok()
                .map(|rd| rd.flatten().any(|e| e.file_name().to_string_lossy().starts_with("hci")))
                .unwrap_or(false);
            if !has_hci && Path::new("/usr/bin/btattach").exists() {
                let _ = Command::new("/usr/bin/btattach")
                    .args(["-B", tty, "-P", "h4"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn();
                std::thread::sleep(Duration::from_millis(800));
            }
        }
    }

    let pre_probe = probe_tesla_wireless();
    if pre_probe.hci_adapters.is_empty() && !pre_probe.usb_bt_dongles.is_empty() {
        let _ = ensure_usb_vhci_bridge();
    }

    let probe = probe_tesla_wireless();
    if probe.hci_adapters.is_empty() {
        return Err("未检测到可用内核蓝牙适配器 (hci*)；当前车辆原车蓝牙由特斯拉 btd 独占，请在手套箱插 ¥15 CSR8510 免驱 USB 蓝牙接收器（内置 /dev/vhci 自动驱动）或串口蓝牙棒".to_owned());
    }

    if !probe.bluez_dbus_ready {
        let bt_bin = if Path::new("/usr/libexec/bluetooth/bluetoothd").exists() {
            "/usr/libexec/bluetooth/bluetoothd"
        } else {
            "/usr/sbin/bluetoothd"
        };
        if !Path::new(bt_bin).exists() {
            return Err("系统未找到 bluetoothd 可执行文件".to_owned());
        }
        let _ = fs::create_dir_all("/var/run/bluetoothd");
        let _ = fs::create_dir_all("/var/lib/bluetooth");
        Command::new(bt_bin)
            .args(["-n", "-E"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|e| format!("启动隔离 BlueZ 失败: {e}"))?;

        for _ in 0..20 {
            std::thread::sleep(Duration::from_millis(150));
            if check_bluez_dbus_sync() {
                break;
            }
        }
    }

    if check_bluez_dbus_sync() {
        Ok(format!("隔离 BlueZ 已就绪 ({})", probe.hci_adapters.join(",")))
    } else {
        Err("BlueZ 启动超时，请检查 D-Bus 策略或串口蓝牙状态".to_owned())
    }
}

/// Pure-Rust `zbus` + raw Linux `AF_BLUETOOTH` implementation of `cars_platform::Bluetooth`.
pub struct TeslaBluezBluetooth {
    rt: tokio::runtime::Handle,
}

impl TeslaBluezBluetooth {
    pub fn new(rt: tokio::runtime::Handle) -> Arc<Self> {
        Arc::new(Self { rt })
    }

    pub async fn list_devices(&self) -> Result<Vec<BtDeviceInfo>, String> {
        let conn = zbus::Connection::system()
            .await
            .map_err(|e| format!("D-Bus 连接失败: {e}"))?;
        let proxy = zbus::Proxy::new(
            &conn,
            "org.bluez",
            "/",
            "org.freedesktop.DBus.ObjectManager",
        )
        .await
        .map_err(|e| format!("BlueZ ObjectManager 不可用: {e}"))?;

        let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
            .call("GetManagedObjects", &())
            .await
            .map_err(|e| format!("查询 BlueZ 设备失败: {e}"))?;

        let mut out = Vec::new();
        for (_path, ifaces) in objs {
            if let Some(props) = ifaces.get("org.bluez.Device1") {
                let address = prop_str(props, "Address").unwrap_or_default();
                if address.is_empty() {
                    continue;
                }
                let name = prop_str(props, "Alias")
                    .or_else(|| prop_str(props, "Name"))
                    .unwrap_or_else(|| address.clone());
                let paired = prop_bool(props, "Paired").unwrap_or(false);
                let connected = prop_bool(props, "Connected").unwrap_or(false);
                let rssi = props.get("RSSI").and_then(|v| i16::try_from(v).ok());
                out.push(BtDeviceInfo {
                    address,
                    name,
                    paired,
                    connected,
                    rssi,
                });
            }
        }
        out.sort_by(|a, b| b.paired.cmp(&a.paired).then(b.connected.cmp(&a.connected)).then(a.name.cmp(&b.name)));
        Ok(out)
    }

    pub async fn trigger_scan(&self, duration_secs: u64) -> Result<(), String> {
        let conn = zbus::Connection::system()
            .await
            .map_err(|e| format!("D-Bus 连接失败: {e}"))?;
        let adapter_path = first_adapter_path(&conn).await?;
        let adapter = zbus::Proxy::new(&conn, "org.bluez", adapter_path.as_str(), "org.bluez.Adapter1")
            .await
            .map_err(|e| format!("打开 BlueZ Adapter1 失败: {e}"))?;
        let _ = adapter.set_property("Powered", true).await;
        let _ = adapter.set_property("Discoverable", true).await;
        let _ = adapter.set_property("Pairable", true).await;
        let _: () = adapter
            .call("StartDiscovery", &())
            .await
            .map_err(|e| format!("开始蓝牙扫描失败: {e}"))?;

        let conn2 = conn.clone();
        let ap2 = adapter_path.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(duration_secs.clamp(4, 25))).await;
            if let Ok(ad) = zbus::Proxy::new(&conn2, "org.bluez", ap2.as_str(), "org.bluez.Adapter1").await {
                let _: Result<(), _> = ad.call("StopDiscovery", &()).await;
            }
        });
        Ok(())
    }

    pub async fn pair_device(&self, address: &str) -> Result<(), String> {
        let conn = zbus::Connection::system()
            .await
            .map_err(|e| format!("D-Bus 连接失败: {e}"))?;
        let adapter_path = first_adapter_path(&conn).await?;
        let dev_path = format!("{}/dev_{}", adapter_path, address.replace(':', "_"));
        let dev = zbus::Proxy::new(&conn, "org.bluez", dev_path.as_str(), "org.bluez.Device1")
            .await
            .map_err(|e| format!("找不到设备 {address}: {e}"))?;
        let _ = dev.set_property("Trusted", true).await;
        let _: () = dev
            .call("Pair", &())
            .await
            .map_err(|e| format!("蓝牙配对失败: {e}"))?;
        Ok(())
    }
}

async fn first_adapter_path(conn: &zbus::Connection) -> Result<String, String> {
    let proxy = zbus::Proxy::new(conn, "org.bluez", "/", "org.freedesktop.DBus.ObjectManager")
        .await
        .map_err(|e| format!("BlueZ ObjectManager 不可用: {e}"))?;
    let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
        .call("GetManagedObjects", &())
        .await
        .map_err(|e| format!("读取 BlueZ 适配器失败: {e}"))?;
    for (path, ifaces) in objs {
        if ifaces.contains_key("org.bluez.Adapter1") {
            return Ok(path.to_string());
        }
    }
    Err("BlueZ 中未发现可用蓝牙适配器".to_owned())
}

fn prop_str(map: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    map.get(key).and_then(|v| String::try_from(v.clone()).ok())
}

fn prop_bool(map: &HashMap<String, OwnedValue>, key: &str) -> Option<bool> {
    map.get(key).and_then(|v| bool::try_from(v).ok())
}

fn prop_u32(map: &HashMap<String, OwnedValue>, key: &str) -> Option<u32> {
    map.get(key).and_then(|v| u32::try_from(v).ok())
}

impl Bluetooth for TeslaBluezBluetooth {
    fn radio_address(&self) -> io::Result<String> {
        let res = self.rt.block_on(async {
            let conn = zbus::Connection::system().await.map_err(io_err)?;
            let ap = first_adapter_path(&conn).await.map_err(io_err)?;
            let adapter = zbus::Proxy::new(&conn, "org.bluez", ap.as_str(), "org.bluez.Adapter1")
                .await
                .map_err(io_err)?;
            adapter.get_property::<String>("Address").await.map_err(io_err)
        });
        res
    }

    fn paired_devices(&self) -> io::Result<Vec<PairedDevice>> {
        self.rt.block_on(async {
            let conn = zbus::Connection::system().await.map_err(io_err)?;
            let proxy = zbus::Proxy::new(&conn, "org.bluez", "/", "org.freedesktop.DBus.ObjectManager")
                .await
                .map_err(io_err)?;
            let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
                .call("GetManagedObjects", &())
                .await
                .map_err(io_err)?;
            let mut devices = Vec::new();
            for (_path, ifaces) in objs {
                if let Some(props) = ifaces.get("org.bluez.Device1") {
                    if !prop_bool(props, "Paired").unwrap_or(false) {
                        continue;
                    }
                    let Some(address) = prop_str(props, "Address") else { continue };
                    let name = prop_str(props, "Alias")
                        .or_else(|| prop_str(props, "Name"))
                        .unwrap_or_else(|| address.clone());
                    let class_of_device = prop_u32(props, "Class").unwrap_or(0);
                    let connected = prop_bool(props, "Connected").unwrap_or(false);
                    devices.push(PairedDevice {
                        name,
                        address,
                        class_of_device,
                        connected,
                    });
                }
            }
            Ok(devices)
        })
    }

    fn connect_rfcomm(
        &self,
        address: &str,
        service: Uuid,
        on_pairing: PairingObserver,
    ) -> io::Result<Box<dyn RfcommLink>> {
        on_pairing(PairingPrompt::Unlock);
        let bdaddr = parse_bdaddr(address)?;
        let channel = sdp_lookup_rfcomm_channel(bdaddr, service).unwrap_or(1);
        let fd = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, BTPROTO_RFCOMM) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let addr = SockAddrRc {
            rc_family: AF_BLUETOOTH as libc::sa_family_t,
            rc_bdaddr: bdaddr,
            rc_channel: channel,
        };
        let rc = unsafe {
            libc::connect(
                fd,
                (&addr as *const SockAddrRc).cast(),
                std::mem::size_of::<SockAddrRc>() as libc::socklen_t,
            )
        };
        if rc != 0 {
            let err = io::Error::last_os_error();
            unsafe { libc::close(fd) };
            return Err(err);
        }
        Ok(Box::new(FdRfcommLink {
            fd: Mutex::new(Some(unsafe { OwnedFd::from_raw_fd(fd) })),
            closed: AtomicBool::new(false),
        }))
    }
}

struct FdRfcommLink {
    fd: Mutex<Option<OwnedFd>>,
    closed: AtomicBool,
}

impl RfcommLink for FdRfcommLink {
    fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        if self.closed.load(Ordering::Acquire) {
            return Ok(0);
        }
        let raw = {
            let g = self.fd.lock();
            match g.as_ref() {
                Some(f) => f.as_raw_fd(),
                None => return Ok(0),
            }
        };
        let n = unsafe { libc::read(raw, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(n as usize)
        }
    }

    fn write_all(&self, mut data: &[u8]) -> io::Result<()> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "rfcomm closed"));
        }
        let raw = {
            let g = self.fd.lock();
            match g.as_ref() {
                Some(f) => f.as_raw_fd(),
                None => return Err(io::Error::new(io::ErrorKind::BrokenPipe, "rfcomm closed")),
            }
        };
        while !data.is_empty() {
            let n = unsafe { libc::write(raw, data.as_ptr().cast(), data.len()) };
            if n < 0 {
                return Err(io::Error::last_os_error());
            }
            data = &data[n as usize..];
        }
        Ok(())
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        if let Some(fd) = self.fd.lock().take() {
            unsafe { libc::shutdown(fd.as_raw_fd(), libc::SHUT_RDWR) };
            drop(fd);
        }
    }
}

fn io_err<E: std::fmt::Display>(e: E) -> io::Error {
    io::Error::other(e.to_string())
}

fn parse_bdaddr(s: &str) -> io::Result<BdAddr> {
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() != 6 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid Bluetooth MAC"));
    }
    let mut b = [0u8; 6];
    for (i, p) in parts.iter().enumerate() {
        b[5 - i] = u8::from_str_radix(p, 16)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid Bluetooth MAC hex"))?;
    }
    Ok(BdAddr { b })
}

/// Minimal pure-Rust L2CAP PSM=1 SDP ServiceSearchAttribute query to find the RFCOMM channel
/// for the 128-bit iAP2 UUID (`00000000-deca-fade-deca-deafdecacafe`).
fn sdp_lookup_rfcomm_channel(bdaddr: BdAddr, service: Uuid) -> io::Result<u8> {
    let fd = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC, BTPROTO_L2CAP) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let _guard = unsafe { OwnedFd::from_raw_fd(fd) };
    let tv = libc::timeval { tv_sec: 5, tv_usec: 0 };
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&tv as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            (&tv as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
    }
    let addr = SockAddrL2 {
        l2_family: AF_BLUETOOTH as libc::sa_family_t,
        l2_psm: 1u16.to_le(),
        l2_bdaddr: bdaddr,
        l2_cid: 0,
        l2_bdaddr_type: 0,
    };
    if unsafe {
        libc::connect(
            fd,
            (&addr as *const SockAddrL2).cast(),
            std::mem::size_of::<SockAddrL2>() as libc::socklen_t,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }

    // Build SDP_ServiceSearchAttributeRequest (0x06) for 128-bit UUID + attr 0x0004 (ProtocolDescriptorList)
    let mut params = Vec::new();
    // ServiceSearchPattern: Sequence(18) -> UUID128(16 bytes)
    params.push(0x35);
    params.push(17);
    params.push(0x1c);
    params.extend_from_slice(service.as_bytes());
    // MaxAttributeByteCount = 1024
    params.extend_from_slice(&1024u16.to_be_bytes());
    // AttributeIDList: Sequence(3) -> uint16(0x0004)
    params.extend_from_slice(&[0x35, 0x03, 0x09, 0x00, 0x04]);
    // ContinuationState = 0
    params.push(0x00);

    let mut req = Vec::with_capacity(5 + params.len());
    req.push(0x06);
    req.extend_from_slice(&1u16.to_be_bytes());
    req.extend_from_slice(&(params.len() as u16).to_be_bytes());
    req.extend_from_slice(&params);

    if unsafe { libc::send(fd, req.as_ptr().cast(), req.len(), 0) } <= 0 {
        return Err(io::Error::last_os_error());
    }
    let mut resp = [0u8; 2048];
    let n = unsafe { libc::recv(fd, resp.as_mut_ptr().cast(), resp.len(), 0) };
    if n <= 7 || resp[0] != 0x07 {
        return Err(io::Error::new(io::ErrorKind::NotFound, "SDP lookup returned no record"));
    }
    // Scan response payload for RFCOMM UUID16 (0x19, 0x00, 0x03) followed by uint8 (0x08, channel)
    let body = &resp[7..(n as usize)];
    for w in body.windows(5) {
        if w[0] == 0x19 && w[1] == 0x00 && w[2] == 0x03 && w[3] == 0x08 && w[4] >= 1 && w[4] <= 30 {
            return Ok(w[4]);
        }
    }
    Err(io::Error::new(io::ErrorKind::NotFound, "RFCOMM channel not found in SDP"))
}
