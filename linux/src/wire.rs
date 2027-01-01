use anyhow::{Context, Result, bail, ensure};
use openssl::{
    base64,
    derive::Deriver,
    md::Md,
    pkey::{Id, PKey},
    pkey_ctx::PkeyCtx,
    rand::rand_bytes,
    symm::{Cipher, decrypt_aead, encrypt_aead},
};
use serde_json::{Value, json};
use socket2::{Domain, Socket, TcpKeepalive, Type};
use std::{
    fs,
    io::{Read, Write},
    net::{SocketAddr, TcpStream, UdpSocket},
    os::unix::fs::{DirBuilderExt, OpenOptionsExt},
    path::Path,
    time::{Duration, Instant},
};

// The Mac no longer holds the key this PC pinned, or holds a different one.
// Retrying cannot succeed until the user forgets the pairing on one side.
#[derive(Debug)]
pub struct Rejected(&'static str);
impl std::fmt::Display for Rejected {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            f,
            "{} If Tidalock was reset or Omarchy was forgotten on the Mac, run `tidalockctl forget` and pair again.",
            self.0
        )
    }
}
impl std::error::Error for Rejected {}

// The first record from the Mac is the earliest proof that both ends derived
// the same keys. A decryption failure there means the pairings differ.
fn first_record(e: anyhow::Error) -> anyhow::Error {
    if e.downcast_ref::<openssl::error::ErrorStack>().is_some() {
        Rejected("The Mac no longer accepts this pairing.").into()
    } else {
        e
    }
}

// A fixed address can go stale when link-local addresses are renegotiated.
fn unreachable(e: &anyhow::Error) -> bool {
    use std::io::ErrorKind::*;
    e.downcast_ref::<std::io::Error>().is_some_and(|e| {
        matches!(
            e.kind(),
            HostUnreachable | NetworkUnreachable | ConnectionRefused | TimedOut
        )
    })
}

pub struct Channel {
    socket: TcpStream,
    key: [u8; 32],
    seq: u64,
}
impl Channel {
    pub fn timeout(&self, limit: Duration) -> Result<()> {
        Ok(self.socket.set_read_timeout(Some(limit))?)
    }
    // For channels that can stay quiet indefinitely. Keepalives still detect a
    // lost cable. A slow disk on the Mac can pause a large file for a while.
    pub fn patient(&self) -> Result<()> {
        self.socket.set_read_timeout(None)?;
        Ok(self
            .socket
            .set_write_timeout(Some(Duration::from_secs(60)))?)
    }
    pub fn send(&mut self, plain: &[u8]) -> Result<()> {
        let mut nonce = [0; 12];
        rand_bytes(&mut nonce)?;
        let mut tag = [0; 16];
        let body = encrypt_aead(
            Cipher::aes_256_gcm(),
            &self.key,
            Some(&nonce),
            &self.seq.to_be_bytes(),
            plain,
            &mut tag,
        )?;
        let mut packet = ((body.len() + 28) as u32).to_be_bytes().to_vec();
        packet.extend(nonce);
        packet.extend(body);
        packet.extend(tag);
        self.socket.write_all(&packet)?;
        self.seq += 1;
        Ok(())
    }
    pub fn recv(&mut self, max: usize) -> Result<Vec<u8>> {
        let mut header = [0; 4];
        self.socket.read_exact(&mut header)?;
        let n = u32::from_be_bytes(header) as usize;
        ensure!((28..=max + 28).contains(&n), "invalid DSS record size {n}");
        let mut data = vec![0; n];
        self.socket.read_exact(&mut data)?;
        let plain = decrypt_aead(
            Cipher::aes_256_gcm(),
            &self.key,
            Some(&data[..12]),
            &self.seq.to_be_bytes(),
            &data[12..n - 16],
            &data[n - 16..],
        )
        .context("DSS authentication failed")?;
        self.seq += 1;
        Ok(plain)
    }
}

fn socket(device: &str, kind: Type) -> Result<Socket> {
    let s = Socket::new(Domain::IPV4, kind, None)?;
    s.bind_device(Some(device.as_bytes())).with_context(|| {
        format!(
            "Cannot bind to {device}. Check the direct cable and interface name with ip -br address"
        )
    })?;
    Ok(s)
}

fn discover(
    device: &str,
    public: &[u8],
    pin: Option<&[u8]>,
    advertise_tiles: bool,
    direct: Option<std::net::Ipv4Addr>,
) -> Result<(SocketAddr, Vec<u8>, bool, bool)> {
    let s = socket(device, Type::DGRAM)?;
    s.set_broadcast(true)?;
    s.bind(&SocketAddr::from(([0; 4], 49378)).into())?;
    let udp: UdpSocket = s.into();
    udp.set_read_timeout(Some(Duration::from_millis(900)))?;
    let beacon = serde_json::to_vec(
        &json!({"role":"main","service":"DSS4","ready":true,"model":"desktopcomputer","name":"Omarchy","adaptive":true,"physicalKeys":true,"filePaste":true,"fileSource":true,"tiles":advertise_tiles.then_some(1),"key":base64::encode_block(public)}),
    )?;
    if let Some(ip) = direct {
        let peer = pin.context("--peer requires an existing pairing")?;
        ensure!(
            !ip.is_multicast() && !ip.is_broadcast() && !ip.is_unspecified(),
            "expected a unicast IPv4 address"
        );
        // The Mac associates the inbound TCP source with our recent UDP identity.
        for _ in 0..3 {
            udp.send_to(&beacon, (ip, 49378))?;
            std::thread::sleep(Duration::from_millis(200));
        }
        return Ok((
            SocketAddr::from((ip, 49379)),
            peer.to_vec(),
            advertise_tiles,
            true,
        ));
    }
    let start = Instant::now();
    let mut buf = [0; 1024];
    eprintln!("Looking for a Secondary Mac on {device}…");
    while start.elapsed() < Duration::from_secs(30) {
        udp.send_to(&beacon, "255.255.255.255:49378")?;
        let deadline = Instant::now() + Duration::from_millis(900);
        while Instant::now() < deadline {
            let (n, mut addr) = match udp.recv_from(&mut buf) {
                Ok(v) => v,
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    break;
                }
                Err(e) => return Err(e.into()),
            };
            if addr.port() != 49378 || n == buf.len() {
                continue;
            }
            let Ok(b) = serde_json::from_slice::<Value>(&buf[..n]) else {
                continue;
            };
            if b["service"] != "DSS4" || b["role"] != "secondary" || b["ready"] != true {
                continue;
            }
            let Some(key) = b["key"].as_str().and_then(|k| base64::decode_block(k).ok()) else {
                continue;
            };
            if key.len() != 32 || key == public {
                continue;
            }
            if pin.is_some_and(|p| p != key) {
                return Err(Rejected(
                    "Mac key changed. Refusing to connect. Verify the Mac before resetting pairing.",
                )
                .into());
            }
            addr.set_port(49379);
            // Give the Mac's polling loop time to register our beacon before accept().
            udp.send_to(&beacon, "255.255.255.255:49378")?;
            std::thread::sleep(Duration::from_millis(350));
            return Ok((addr, key, b["tiles"] == 1, b["desktop"] == 1));
        }
    }
    bail!("No ready Mac found. Check IPv4 on both ends, UDP 49378 and Secondary Mac permissions.")
}

#[derive(Clone, Copy, PartialEq)]
pub enum Mode {
    Auto,
    Native,
    Virtual,
    Reverse(bool),
}
pub struct Session {
    pub rx: Channel,
    pub tx: Channel,
    pub control: bool,
    pub tiled: bool,
    pub max_hz: u8,
    pub extent: (u32, u32),
    pub display: Option<crate::display::Mode>,
    pub peer: Peer,
}

// Everything needed to open more channels to the Mac behind this session.
#[derive(Clone)]
pub struct Peer {
    device: String,
    ip: std::net::IpAddr,
    identity: PKey<openssl::pkey::Private>,
    key: Vec<u8>,
    challenges: [u8; 64],
}
impl Peer {
    pub fn open(&self, name: &[u8; 4], port: u16) -> Result<(Channel, Channel)> {
        let context = [name.as_slice(), &self.challenges].concat();
        let addr = (self.ip, port).into();
        let (mut rx, mut tx, _) =
            channels(&self.device, addr, &self.identity, &self.key, &context)?;
        tx.send(b"ready")?;
        ensure!(rx.recv(5)? == b"ready", "Mac channel handshake rejected");
        Ok((rx, tx))
    }
}
pub fn connect(
    device: &str,
    dir: &Path,
    rate: Option<u8>,
    mode: Mode,
    direct: Option<std::net::Ipv4Addr>,
) -> Result<Session> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let path = dir.join("pair");
    let saved = match fs::read(&path) {
        Ok(data) => {
            ensure!(data.len() == 64, "invalid pairing file");
            Some(data)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(e.into()),
    };
    let identity = match &saved {
        Some(d) => PKey::private_key_from_raw_bytes(&d[..32], Id::X25519)?,
        None => PKey::generate_x25519()?,
    };
    let public = identity.raw_public_key()?;
    let pin = saved.as_ref().map(|d| &d[32..]);
    // Pairing needs the Mac's beacon, so a fixed address applies only once paired.
    let direct = direct.filter(|_| pin.is_some());
    let mut found = discover(device, &public, pin, rate.is_some(), direct)?;
    let (mut rx, mut tx, challenges) = match channels(device, found.0, &identity, &found.1, b"DSS4")
    {
        Err(e) if direct.is_some() && unreachable(&e) => {
            eprintln!(
                "Mac not reachable at {}: {e}. Searching on {device}…",
                found.0.ip()
            );
            // Discovery still requires the pinned key.
            found = discover(device, &public, pin, rate.is_some(), None)?;
            channels(device, found.0, &identity, &found.1, b"DSS4")?
        }
        result => result?,
    };
    let (addr, peer, supports_tiles, desktop) = found;
    let native = mode == Mode::Native || (mode == Mode::Auto && desktop && rate.is_some());
    let reverse = matches!(mode, Mode::Reverse(_));
    ensure!(
        !reverse || saved.is_some(),
        "Pair with the Mac before sharing Omarchy"
    );
    ensure!(
        !(native || reverse) || (desktop && supports_tiles && rate.is_some()),
        "This mode requires the desktop-enabled Mac build and tiles"
    );
    // Both endpoints must offer TIL1 to switch away from the strip codec.
    let offer = rate.filter(|_| supports_tiles);
    if let Some(rate) = offer {
        let mut offer = *b"TIL1x";
        offer[4] = rate;
        if native {
            offer[..4].copy_from_slice(b"NAT1")
        }
        if let Mode::Reverse(control) = mode {
            offer[..4].copy_from_slice(b"REV1");
            offer[4] = u8::from(control)
        }
        tx.send(&offer)?
    } else {
        tx.send(b"ready")?
    }
    let answer = rx.recv(5).map_err(first_record)?;
    let negotiated = match answer.as_slice() {
        b"ready" => None,
        [b'T', b'I', b'L', b'1', remote @ 60..=120] => offer.map(|r| r.min(*remote)),
        _ => bail!("invalid DSS format offer"),
    };
    let tiles = negotiated.is_some();
    ensure!(tiles || !(native || reverse), "Mac rejected desktop mode");
    if let Some(hz) = negotiated {
        eprintln!("TIL1 negotiated at up to {hz} Hz");
    } else {
        eprintln!("Using legacy 60 Hz strips");
    }
    if saved.is_none() {
        eprintln!("Approve Omarchy with Pair & Allow on the directly connected Mac.");
    }
    rx.socket.set_read_timeout(Some(Duration::from_secs(120)))?;
    let approval = rx.recv(if reverse { 11 } else { 1 })?;
    let control = match approval.first() {
        Some(0) => false,
        Some(1) => true,
        _ => bail!("invalid approval"),
    };
    let display = (approval.len() > 1)
        .then(|| crate::display::Mode::parse(&approval[1..]))
        .transpose()?;
    if saved.is_none() {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)?;
        file.write_all(&[identity.raw_private_key()?, peer.clone()].concat())?;
        file.sync_all()?;
    }
    // Cache only after authenticated approval. The public key remains authoritative.
    if let Err(error) = fs::write(dir.join("address"), addr.ip().to_string()) {
        eprintln!("Could not cache Mac address for menu: {error}");
    }
    if let Mode::Reverse(allowed) = mode {
        ensure!(allowed == control, "unexpected reverse control permission")
    }
    let extent = if native {
        let d = rx.recv(4)?;
        ensure!(d.len() == 4, "invalid display dimensions");
        let w = u16::from_be_bytes([d[0], d[1]]) as u32;
        let h = u16::from_be_bytes([d[2], d[3]]) as u32;
        ensure!(
            (1..=crate::frame::WIDTH).contains(&w) && (1..=crate::frame::HEIGHT).contains(&h),
            "unsupported desktop {w}×{h}"
        );
        (w, h)
    } else {
        (crate::frame::WIDTH, crate::frame::HEIGHT)
    };
    rx.socket.set_read_timeout(None)?;
    Ok(Session {
        rx,
        tx,
        control,
        tiled: tiles,
        max_hz: negotiated.unwrap_or(60),
        extent,
        display,
        peer: Peer {
            device: device.to_string(),
            ip: addr.ip(),
            identity,
            key: peer,
            challenges,
        },
    })
}

impl Channel {
    pub fn close(&self) {
        let _ = self.socket.shutdown(std::net::Shutdown::Both);
    }
    pub fn tile_packet(&mut self) -> Result<Vec<u8>> {
        const CHUNK: usize = 512 * 1024;
        let mut packet = self.recv(CHUNK)?;
        if packet.len() == CHUNK {
            loop {
                let part = self.recv(CHUNK.min(crate::tiles::LIMIT - packet.len()))?;
                packet.extend_from_slice(&part);
                if part.len() < CHUNK {
                    break;
                }
            }
        }
        Ok(packet)
    }
}

fn channel(stream: &TcpStream, secret: &[u8], salt: &[u8], role: &[u8]) -> Result<Channel> {
    let mut k = PkeyCtx::new_id(Id::HKDF)?;
    k.derive_init()?;
    k.set_hkdf_md(Md::sha256())?;
    k.set_hkdf_salt(salt)?;
    k.set_hkdf_key(secret)?;
    k.add_hkdf_info(role)?;
    let mut key = [0; 32];
    k.derive(Some(&mut key))?;
    Ok(Channel {
        socket: stream.try_clone()?,
        key,
        seq: 0,
    })
}

fn channels(
    device: &str,
    addr: SocketAddr,
    identity: &PKey<openssl::pkey::Private>,
    peer: &[u8],
    context: &[u8],
) -> Result<(Channel, Channel, [u8; 64])> {
    let s = socket(device, Type::STREAM)?;
    s.connect_timeout(&addr.into(), Duration::from_secs(8))?;
    s.set_tcp_keepalive(
        &TcpKeepalive::new()
            .with_time(Duration::from_secs(5))
            .with_interval(Duration::from_secs(2))
            .with_retries(3),
    )?;
    let mut stream: TcpStream = s.into();
    stream.set_nodelay(true)?;
    stream.set_write_timeout(Some(Duration::from_secs(3)))?;
    stream.set_read_timeout(Some(Duration::from_secs(10)))?;
    let mut mine = [0; 32];
    rand_bytes(&mut mine)?;
    stream.write_all(&mine)?;
    let mut theirs = [0; 32];
    stream.read_exact(&mut theirs)?;
    let other = PKey::public_key_from_raw_bytes(peer, Id::X25519)?;
    let mut d = Deriver::new(identity)?;
    d.set_peer(&other)?;
    let secret = d.derive_to_vec()?;
    let salt = [context, peer, &identity.raw_public_key()?, &theirs, &mine].concat();
    let tx = channel(&stream, &secret, &salt, b"input")?;
    let rx = channel(&stream, &secret, &salt, b"display")?;
    let mut challenges = [0; 64];
    challenges[..32].copy_from_slice(&theirs);
    challenges[32..].copy_from_slice(&mine);
    Ok((rx, tx, challenges))
}

// Menu commands are authenticated separately from screen and input data.
// Only fixed verbs are passed to the local controller, never remote text.
pub fn menu(device: &str, dir: &Path, ip: Option<std::net::Ipv4Addr>) -> Result<()> {
    let pair = fs::read(dir.join("pair")).context("Pair the Mac before enabling the menu")?;
    ensure!(pair.len() == 64, "invalid pairing");
    let identity = PKey::private_key_from_raw_bytes(&pair[..32], Id::X25519)?;
    // Video sessions refresh the cached address after each authenticated
    // discovery, so it can recover from a stale fixed address.
    let cached = fs::read_to_string(dir.join("address"))
        .ok()
        .and_then(|a| a.trim().parse().ok());
    let mut candidates = ip.into_iter().chain(cached.filter(|c| Some(*c) != ip));
    let mut ip = candidates.next().context("Connect to the Mac first")?;
    let (mut rx, mut tx, _) = loop {
        match channels(device, (ip, 49380).into(), &identity, &pair[32..], b"DSM1") {
            Err(e) if unreachable(&e) => match candidates.next() {
                Some(next) => {
                    eprintln!("Mac menu not reachable at {ip}: {e}. Trying {next}…");
                    ip = next;
                }
                None => return Err(e),
            },
            result => break result?,
        }
    };
    tx.send(b"ready")?;
    ensure!(
        rx.recv(5).map_err(first_record)? == b"ready",
        "Mac menu handshake rejected"
    );
    rx.socket.set_read_timeout(None)?;
    let controller = std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .context("missing home")?
        .join(".local/lib/tidalock/tidalockctl");
    std::process::Command::new(&controller)
        .arg("linked")
        .status()?;
    loop {
        let packet = rx.recv(1)?;
        let action = match packet.as_slice() {
            [0] => "stop",
            [1] => "native",
            [2] => "virtual",
            [3] => "reverse",
            [4] => "watch",
            _ => bail!("invalid menu command"),
        };
        let status = std::process::Command::new(&controller)
            .args(["remote", action])
            .status()?;
        tx.send(&[match status.code() {
            Some(0) => 0,
            Some(1) => 1,
            _ => 2,
        }])?;
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::net::TcpListener;

    type Pair = (Channel, Channel);

    // Accept one audio channel the way the Mac does.
    pub fn accept(
        listener: &TcpListener,
        mac: &PKey<openssl::pkey::Private>,
        linux: &[u8],
        name: &[u8],
        video: [u8; 64],
    ) -> Result<Pair> {
        let (mut stream, _) = listener.accept()?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        let mine = [3; 32];
        stream.write_all(&mine)?;
        let mut theirs = [0; 32];
        stream.read_exact(&mut theirs)?;
        let other = PKey::public_key_from_raw_bytes(linux, Id::X25519)?;
        let mut d = Deriver::new(mac)?;
        d.set_peer(&other)?;
        let secret = d.derive_to_vec()?;
        let salt = [name, &video, &mac.raw_public_key()?, linux, &mine, &theirs].concat();
        let mut tx = channel(&stream, &secret, &salt, b"display")?;
        let mut rx = channel(&stream, &secret, &salt, b"input")?;
        tx.send(b"ready")?;
        ensure!(rx.recv(5)? == b"ready", "Linux handshake rejected");
        Ok((rx, tx))
    }

    pub fn pair(
        linux_name: &[u8; 4],
        mac_name: &'static [u8; 4],
        linux_video: [u8; 64],
        mac_video: [u8; 64],
    ) -> Result<(Pair, Pair)> {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let addr = listener.local_addr()?;
        let mac = PKey::generate_x25519()?;
        let identity = PKey::generate_x25519()?;
        let linux = identity.raw_public_key()?;
        let peer = Peer {
            device: "lo".into(),
            ip: addr.ip(),
            key: mac.raw_public_key()?,
            identity,
            challenges: linux_video,
        };
        let host = std::thread::spawn(move || accept(&listener, &mac, &linux, mac_name, mac_video));
        let linux = peer.open(linux_name, addr.port());
        let host = host.join().unwrap();
        Ok((linux?, host?))
    }
}
