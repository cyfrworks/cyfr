// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 CYFR Works Inc.

//! A real `cyfr-teller`, run as a user of its own.
//!
//! The teller does no job for the user it runs as, and hangs up on every
//! other but the home's: the kernel says which that is. A test is one user,
//! so the teller is given another by Docker, in a container that has the
//! machine's own libraries, the program and nothing else. Where there is no
//! Docker the test fails and says so.

use std::fs::Permissions;
use std::io::{Read as _, Write as _};
use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

use hpke::aead::AesGcm256;
use hpke::kdf::HkdfSha256;
use hpke::kem::DhP256HkdfSha256;
use hpke::rand_core::{TryCryptoRng, TryRng};
use hpke::{Deserializable as _, Kem, OpModeS, Serializable as _, single_shot_seal_with_rng};
use prima::b64;
use prima::teller::{Binding, IntakeKey, Sealed};

/// The one host whose address may be a private one, by the teller's policy.
pub const UPSTREAM: &str = "up.example";

/// What `command` came to. A program that is not there fails the test.
fn run(command: &mut Command) -> Output {
    let output = command.stdin(Stdio::null()).output();
    output.unwrap_or_else(|why| panic!("{command:?} did not run, and this test needs it: {why}"))
}

/// All that `command` wrote, once it has succeeded.
fn said(command: &mut Command) -> String {
    let output = run(command);
    assert!(
        output.status.success(),
        "{command:?} failed, and this test needs it: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap().trim().to_owned()
}

fn docker(args: &[&str]) -> String {
    said(Command::new("docker").args(args))
}

/// Whether `program` is there and newer than all it was built of, as the
/// list Cargo left beside it has that.
fn is_built(program: &Path) -> bool {
    let changed = |path: &Path| std::fs::metadata(path).and_then(|it| it.modified()).ok();
    let (Some(built), Ok(list)) = (
        changed(program),
        std::fs::read_to_string(program.with_extension("d")),
    ) else {
        return false;
    };
    let sources = list.split_once(": ").map_or("", |(_, sources)| sources);
    let sources = sources.trim_end().replace("\\ ", "\0");
    !sources.is_empty()
        && sources.split(' ').all(|source| {
            changed(Path::new(&source.replace('\0', " "))).is_some_and(|it| it <= built)
        })
}

/// The teller of this very tree, built as this test was. `cargo test -p
/// sanctum` builds no other crate's programs, so it is built here where it
/// is not there or is not of the sources as they are.
fn program() -> PathBuf {
    static BUILDING: Mutex<()> = Mutex::new(());
    let _alone = BUILDING.lock().unwrap();
    let target = Path::new(env!("CARGO_TARGET_TMPDIR")).parent().unwrap();
    let program = target.join("debug/cyfr-teller");
    if !is_built(&program) {
        let cargo = std::env::var_os("CARGO").unwrap_or_else(|| "cargo".into());
        said(
            Command::new(cargo)
                .args(["build", "--locked", "-p", "teller", "--bin", "cyfr-teller"])
                .arg("--target-dir")
                .arg(target)
                .current_dir(env!("CARGO_MANIFEST_DIR")),
        );
        assert!(program.exists(), "Cargo built no {}", program.display());
    }
    program
}

/// A folder of the test's own, removed with it.
pub struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        static MADE: AtomicUsize = AtomicUsize::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let name = format!("cyfr-live-{}-{nth}", std::process::id());
        let path = std::env::temp_dir().join(name);
        std::fs::create_dir(&path).unwrap();
        Self(path)
    }

    /// Writes a file that every user may read.
    fn put(&self, name: &str, text: &str) -> PathBuf {
        let path = self.0.join(name);
        std::fs::write(&path, text).unwrap();
        std::fs::set_permissions(&path, Permissions::from_mode(0o644)).unwrap();
        path
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// A teller at its socket, which this test's user is the home of.
pub struct Teller {
    /// Its container's, and its image's.
    name: String,
    shared: Scratch,
}

impl Teller {
    /// One that takes `roots` for who may vouch for a host, beside the
    /// public authorities, and `UPSTREAM` for a private host.
    pub fn start(roots: &[&str]) -> Self {
        let program = program();
        let shared = Scratch::new();
        // It makes its socket here, as another user.
        std::fs::set_permissions(&shared.0, Permissions::from_mode(0o777)).unwrap();
        let copy = shared.0.join("cyfr-teller");
        std::fs::copy(program, &copy).unwrap();
        std::fs::set_permissions(&copy, Permissions::from_mode(0o755)).unwrap();
        let policy = serde_json::json!({
            "private_hosts": [UPSTREAM],
            "certificate_roots": roots,
        });
        shared.put("policy.json", &policy.to_string());

        let name = shared.0.file_name().unwrap().to_str().unwrap().to_owned();
        let teller = Self { name, shared };
        teller.run();
        teller
    }

    fn run(&self) {
        let own = std::fs::metadata(&self.shared.0).unwrap();
        let (home, group) = (own.uid(), own.gid());
        let itself = home + 1;
        // An image with nothing in it: Docker runs none without one.
        let empty = self.shared.put("empty.tar", "");
        std::fs::write(&empty, [0; 1024]).unwrap();
        docker(&["import", empty.to_str().unwrap(), &self.name]);

        let user = format!("{itself}:{group}");
        let folder = format!("/teller:uid={itself},mode=0700");
        let shared = format!("{}:/shared", self.shared.0.display());
        let mut command = Command::new("docker");
        // Its upstream is an address of this machine's.
        command
            .args(["run", "--detach", "--rm", "--name", &self.name])
            .args(["--user", &user, "--network", "host"])
            .args(["--cap-drop", "ALL", "--read-only"])
            .args(["--security-opt", "no-new-privileges"])
            .args(["--memory", "128m", "--memory-swap", "128m"])
            .args(["--tmpfs", &folder, "--volume", &shared]);
        for library in ["/usr", "/lib", "/lib64"] {
            if Path::new(library).exists() {
                command.args(["--volume", &format!("{library}:{library}:ro")]);
            }
        }
        let start = "cp /shared/policy.json /teller/ && exec /shared/cyfr-teller \"$@\"";
        command
            .args([&self.name, "/usr/bin/sh", "-c", start, "sh"])
            .args(["--dir", "/teller", "--socket", "/shared/teller.sock"])
            .args(["--home-uid", &home.to_string()]);
        said(&mut command);
        let began = Instant::now();
        while !self.socket().exists() {
            let waited = began.elapsed();
            assert!(waited < Duration::from_secs(20), "it does not listen");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    pub fn socket(&self) -> PathBuf {
        self.shared.0.join("teller.sock")
    }

    /// The most memory it had at any time, of what it is given: its own, and
    /// what the kernel holds for it (cgroup v2).
    pub fn had_at_most(&self) -> u64 {
        let process = docker(&["inspect", "--format", "{{.State.Pid}}", &self.name]);
        let group = std::fs::read_to_string(format!("/proc/{process}/cgroup")).unwrap();
        let group = group.trim().strip_prefix("0::").unwrap();
        let peak = std::fs::read_to_string(format!("/sys/fs/cgroup{group}/memory.peak"));
        peak.unwrap().trim().parse().unwrap()
    }
}

impl Drop for Teller {
    fn drop(&mut self) {
        // A test that failed is already on its way out, and says more with
        // what the teller logged.
        if std::thread::panicking() {
            let logged = run(Command::new("docker").args(["logs", &self.name]));
            eprintln!("{}", String::from_utf8_lossy(&logged.stderr));
        }
        run(Command::new("docker").args(["rm", "--force", &self.name]));
        run(Command::new("docker").args(["rmi", "--force", &self.name]));
    }
}

/// An address of this machine's that is not its loopback, which a teller
/// never dials: the one it has towards its containers.
pub fn own_address() -> std::net::Ipv4Addr {
    let gateway = "{{(index .IPAM.Config 0).Gateway}}";
    let said = docker(&["network", "inspect", "bridge", "--format", gateway]);
    said.parse()
        .unwrap_or_else(|_| panic!("Docker's bridge has no address: {said}"))
}

/// The system's random bytes, as `hpke` asks for them.
struct Draws;

impl TryRng for Draws {
    type Error = std::convert::Infallible;

    fn try_next_u32(&mut self) -> Result<u32, Self::Error> {
        let mut bytes = [0; 4];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u32::from_le_bytes(bytes))
    }

    fn try_next_u64(&mut self) -> Result<u64, Self::Error> {
        let mut bytes = [0; 8];
        self.try_fill_bytes(&mut bytes)?;
        Ok(u64::from_le_bytes(bytes))
    }

    fn try_fill_bytes(&mut self, bytes: &mut [u8]) -> Result<(), Self::Error> {
        getrandom::fill(bytes).unwrap();
        Ok(())
    }
}

impl TryCryptoRng for Draws {}

/// `document` as the kernel's form seals it (`teller_intake.json`).
pub fn seal_as_a_browser(key: &IntakeKey, binding: &Binding, document: &str) -> Sealed {
    let public = b64::decode_url(&key.public_key).unwrap();
    let (enc, ciphertext) = single_shot_seal_with_rng::<AesGcm256, HkdfSha256, DhP256HkdfSha256>(
        &OpModeS::Base,
        &<DhP256HkdfSha256 as Kem>::PublicKey::from_bytes(&public).unwrap(),
        format!("cyfr-teller/v1/intake{}", key.kid).as_bytes(),
        document.as_bytes(),
        binding.canonical().unwrap().as_bytes(),
        &mut Draws,
    )
    .unwrap();
    Sealed {
        kid: key.kid.clone(),
        enc: b64::encode_url(&enc.to_bytes()),
        ciphertext: b64::encode_url(&ciphertext),
    }
}

/// A certificate authority of the test's own, and what `UPSTREAM` shows of
/// it.
pub struct Authority(Scratch);

impl Authority {
    pub fn new() -> Self {
        let folder = Scratch::new();
        folder.put("names", &format!("subjectAltName=DNS:{UPSTREAM}\n"));
        let openssl = |args: &str| {
            let args = args.split(' ');
            said(Command::new("openssl").args(args).current_dir(&folder.0));
        };
        let new = "-newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes";
        openssl(&format!(
            "req -x509 {new} -keyout root.key -out root.crt -days 2 -subj /CN=live"
        ));
        openssl(&format!(
            "req {new} -keyout host.key -out host.csr -subj /CN={UPSTREAM}"
        ));
        openssl(
            "x509 -req -in host.csr -CA root.crt -CAkey root.key -CAcreateserial \
             -days 2 -extfile names -out host.crt",
        );
        Self(folder)
    }

    pub fn root(&self) -> String {
        std::fs::read_to_string(self.0.0.join("root.crt")).unwrap()
    }

    /// `UPSTREAM` at `address`, for so many `connections` one after another:
    /// OpenSSL's own server, since no crate here may speak TLS. It listens
    /// once this is back.
    pub fn serves(&self, address: std::net::SocketAddrV4, connections: usize) -> Secured {
        // One more, for the connection that finds it listening and says
        // nothing.
        let accepted = (connections + 1).to_string();
        let child = Command::new("openssl")
            .args(["s_server", "-quiet", "-alpn", "http/1.1"])
            .args(["-naccept", &accepted])
            .args(["-cert", "host.crt", "-key", "host.key"])
            .args(["-accept", &address.to_string()])
            .current_dir(&self.0.0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn();
        let server = Secured(child.unwrap_or_else(|why| panic!("openssl did not run: {why}")));
        listens(address);
        server
    }

    /// `UPSTREAM` at `address`, for all who connect at once: it shakes hands
    /// with each, and reads nothing that is sent it from then on. OpenSSL's own
    /// server has one at a time, so it is Python's.
    pub fn stalls(&self, address: std::net::SocketAddrV4) -> Stalled {
        const SERVER: &str = r#"
import socket, ssl, sys, threading
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain("host.crt", "host.key")
tls.set_alpn_protocols(["http/1.1"])
kept = []
def shakes(stream):
    try:
        kept.append(tls.wrap_socket(stream, server_side=True))
    except OSError:
        pass
listener = socket.create_server((sys.argv[1], int(sys.argv[2])), backlog=512)
while True:
    threading.Thread(target=shakes, args=(listener.accept()[0],), daemon=True).start()
"#;
        let child = Command::new("python3")
            .args(["-I", "-c", SERVER])
            .args([address.ip().to_string(), address.port().to_string()])
            .current_dir(&self.0.0)
            .stdin(Stdio::null())
            .spawn();
        let server = Stalled(child.unwrap_or_else(|why| panic!("python3 did not run: {why}")));
        listens(address);
        server
    }
}

/// Waits until somebody listens at `address`.
fn listens(address: std::net::SocketAddrV4) {
    let began = Instant::now();
    while std::net::TcpStream::connect(address).is_err() {
        assert!(
            began.elapsed() < Duration::from_secs(10),
            "it never listened"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}

/// A server that takes nothing, until this is gone.
pub struct Stalled(Child);

impl Drop for Stalled {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// A server that speaks TLS, and what goes through it.
pub struct Secured(Child);

impl Secured {
    /// Reads the next connection's request whole, answers `answer` and
    /// says what came. A request says how long its body is, or has none.
    pub fn answers(&mut self, answer: &str) -> String {
        let (from, to) = (
            self.0.stdout.as_mut().unwrap(),
            self.0.stdin.as_mut().unwrap(),
        );
        let (mut came, mut byte) = (Vec::new(), [0]);
        let mut left = None;
        while left != Some(0) {
            assert_eq!(from.read(&mut byte).unwrap(), 1, "it hung up");
            came.extend(byte);
            left = match left {
                Some(left) => Some(left - 1),
                None if came.ends_with(b"\r\n\r\n") => {
                    let head = std::str::from_utf8(&came).unwrap();
                    let length = head
                        .lines()
                        .find_map(|line| line.strip_prefix("content-length: "));
                    Some(length.map_or(0, |length| length.parse().unwrap()))
                }
                None => None,
            };
        }
        to.write_all(answer.as_bytes()).unwrap();
        to.flush().unwrap();
        String::from_utf8(came).unwrap()
    }
}

/// It is through once the last of its connections has read its answer and
/// hung up. One that still waits for a connection nobody makes is stopped.
impl Drop for Secured {
    fn drop(&mut self) {
        let began = Instant::now();
        while began.elapsed() < Duration::from_secs(5) {
            if matches!(self.0.try_wait(), Ok(Some(_))) {
                return;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
