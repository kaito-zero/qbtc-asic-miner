//! qbtc-softminer: a multi-threaded CPU stand-in for the QBTC miner hardware.
//!
//! It speaks exactly the byte protocol of `rtl/host_uart.sv` on stdin/stdout,
//! so the host program (`host/qbtc_miner.py --native`) drives it the same way
//! it drives an FPGA board over a serial port. Each worker thread plays the
//! role of one hardware core and uses the same per-core nonce slicing as
//! `rtl/miner_top.sv` (top nonce byte + core index).
//!
//! PoW (quantum-btc `src/block.rs` Block::calculate_hash and
//! `src/consensus/mod.rs` verify_proof_of_work): single SHA-256 over the
//! 120-byte header; valid iff u64::from_be_bytes(hash[0..8]) <= target.
//!
//! Modes
//!   qbtc-softminer [--threads N]                     device mode (stdin/stdout)
//!   qbtc-softminer --selftest                        genesis block check
//!   qbtc-softminer --bench [--threads N] [--seconds S]
//!   qbtc-softminer --scan HEADER_HEX START COUNT TARGET_HEX
//!       prints every nonce in [START, START+COUNT) whose hash prefix <= target
//!       (one hex nonce per line) - used by the tests to compare with the model.

use sha2::digest::generic_array::{typenum::U64, GenericArray};
use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant};

type Block = GenericArray<u8, U64>;

const SHA256_IV: [u32; 8] = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

// ---------------------------------------------------------------------------
// Protocol constants (mirror of host/qbtc_host/protocol.py and rtl/host_uart.sv)
// ---------------------------------------------------------------------------
const SOF_HOST: u8 = 0x51;
const SOF_DEV: u8 = 0x71;
const CMD_JOB: u8 = 0x01;
const CMD_STOP: u8 = 0x02;
const CMD_STATUS: u8 = 0x03;
const CMD_PING: u8 = 0x04;
const T_FOUND: u8 = 0x81;
const T_STATUS: u8 = 0x82;
const T_ACK: u8 = 0x83;
const T_INFO: u8 = 0x84;
const ACK_OK: u8 = 0;
const ACK_BAD_CRC: u8 = 1;
const ACK_UNKNOWN_CMD: u8 = 2;
const JOB_PAYLOAD_LEN: usize = 129;
const PROTOCOL_VERSION: u8 = 1;
/// INFO engine code. 1 = pipelined RTL, 0 = iterative RTL, 2 = software (this program).
const ENGINE_SOFTWARE: u8 = 2;

fn crc8(data: &[u8]) -> u8 {
    let mut crc: u8 = 0;
    for &b in data {
        crc ^= b;
        for _ in 0..8 {
            crc = if crc & 0x80 != 0 { (crc << 1) ^ 0x07 } else { crc << 1 };
        }
    }
    crc
}

fn dev_frame(ftype: u8, payload: &[u8]) -> [u8; 12] {
    let mut f = [0u8; 12];
    f[0] = SOF_DEV;
    f[1] = ftype;
    f[2..2 + payload.len()].copy_from_slice(payload);
    f[11] = crc8(&f[1..11]);
    f
}

// ---------------------------------------------------------------------------
// Hashing
// ---------------------------------------------------------------------------

/// Everything that is constant for one job, precomputed once.
#[derive(Clone)]
struct Work {
    midstate: [u32; 8], // SHA-256 state after block 1 (header bytes 0..63)
    block2: [u8; 64],   // header bytes 64..119 + padding; nonce at offset 40..48
    target: u64,        // report threshold (share target)
}

fn header_bytes(ts: u64, prev: &[u8], merkle: &[u8], commit: &[u8], nonce: u64, target: u64) -> [u8; 120] {
    let mut h = [0u8; 120];
    h[0..8].copy_from_slice(&ts.to_be_bytes());
    h[8..40].copy_from_slice(prev);
    h[40..72].copy_from_slice(merkle);
    h[72..104].copy_from_slice(commit);
    h[104..112].copy_from_slice(&nonce.to_be_bytes());
    h[112..120].copy_from_slice(&target.to_be_bytes());
    h
}

/// Block 3 of every QBTC header hash: 56 zero bytes and the bit length 960.
fn block3() -> Block {
    let mut b = [0u8; 64];
    b[56..64].copy_from_slice(&960u64.to_be_bytes());
    *Block::from_slice(&b)
}

impl Work {
    fn new(header: &[u8; 120], cmp_target: u64) -> Work {
        let mut midstate = SHA256_IV;
        sha2::compress256(&mut midstate, &[*Block::from_slice(&header[0..64])]);
        let mut block2 = [0u8; 64];
        block2[0..56].copy_from_slice(&header[64..120]);
        block2[56] = 0x80;
        Work { midstate, block2, target: cmp_target }
    }

    /// Full SHA-256 state of the header hash for one nonce.
    #[inline(always)]
    fn state(&self, b2: &mut Block, b3: &Block, nonce: u64) -> [u32; 8] {
        b2[40..48].copy_from_slice(&nonce.to_be_bytes());
        let mut s = self.midstate;
        sha2::compress256(&mut s, std::slice::from_ref(b2));
        sha2::compress256(&mut s, std::slice::from_ref(b3));
        s
    }
}

#[inline(always)]
fn prefix(s: &[u32; 8]) -> u64 {
    ((s[0] as u64) << 32) | s[1] as u64
}

fn digest_hex(s: &[u32; 8]) -> String {
    s.iter().map(|w| format!("{:08x}", w)).collect()
}

fn hex_decode(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).ok()).collect()
}

// ---------------------------------------------------------------------------
// Device emulation
// ---------------------------------------------------------------------------

struct Job {
    id: u8,
    gen: u64,
    work: Work,
    start_nonce: u64,
}

struct Shared {
    job: RwLock<Option<Arc<Job>>>,
    gen: AtomicU64,          // bumped on every JOB and STOP
    running: AtomicBool,
    counters: Vec<AtomicU64>, // hashes done for the current job, per thread
    out: Mutex<io::Stdout>,
}

impl Shared {
    fn send(&self, frame: &[u8]) {
        let mut out = self.out.lock().unwrap();
        // A closed pipe means the host is gone; the main loop exits on stdin EOF.
        let _ = out.write_all(frame);
        let _ = out.flush();
    }
}

/// How many nonces a worker hashes between checks for a new job.
const BATCH: u64 = 1 << 14;

fn worker(core: usize, sh: Arc<Shared>, found: mpsc::Sender<(u64, u8, u64)>) {
    let b3 = block3();
    let mut seen_gen = u64::MAX;
    let mut job: Option<Arc<Job>> = None;
    let mut nonce = 0u64;
    let mut b2 = Block::default();
    loop {
        let g = sh.gen.load(Ordering::Acquire);
        if g != seen_gen {
            seen_gen = g;
            job = sh.job.read().unwrap().clone();
            if let Some(j) = &job {
                // Same per-core slicing as rtl/miner_top.sv: top byte + core index.
                let top = ((j.start_nonce >> 56) as u8).wrapping_add(core as u8) as u64;
                nonce = (top << 56) | (j.start_nonce & 0x00FF_FFFF_FFFF_FFFF);
                b2.copy_from_slice(&j.work.block2);
            }
        }
        let j = match (&job, sh.running.load(Ordering::Acquire)) {
            (Some(j), true) if j.gen == g => j,
            _ => {
                thread::sleep(Duration::from_millis(2));
                continue;
            }
        };
        let target = j.work.target;
        for _ in 0..BATCH {
            let s = j.work.state(&mut b2, &b3, nonce);
            if prefix(&s) <= target {
                let _ = found.send((j.gen, j.id, nonce));
            }
            nonce = nonce.wrapping_add(1);
        }
        sh.counters[core].fetch_add(BATCH, Ordering::Relaxed);
    }
}

fn device_mode(threads: usize) -> io::Result<()> {
    let sh = Arc::new(Shared {
        job: RwLock::new(None),
        gen: AtomicU64::new(0),
        running: AtomicBool::new(false),
        counters: (0..threads).map(|_| AtomicU64::new(0)).collect(),
        out: Mutex::new(io::stdout()),
    });

    // FOUND frames go out from one thread; results from a replaced job are dropped,
    // which is what the hardware does when a new job flushes the pipeline.
    let (tx, rx) = mpsc::channel::<(u64, u8, u64)>();
    {
        let sh = sh.clone();
        thread::spawn(move || {
            for (gen, id, nonce) in rx {
                if gen == sh.gen.load(Ordering::Acquire) {
                    let mut p = [0u8; 9];
                    p[0] = id;
                    p[1..9].copy_from_slice(&nonce.to_be_bytes());
                    sh.send(&dev_frame(T_FOUND, &p));
                }
            }
        });
    }
    for core in 0..threads {
        let (sh, tx) = (sh.clone(), tx.clone());
        thread::spawn(move || worker(core, sh, tx));
    }
    drop(tx);

    let mut rx_buf: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 4096];
    let mut stdin = io::stdin().lock();
    let mut job_id: u8 = 0;
    loop {
        let n = stdin.read(&mut chunk)?;
        if n == 0 {
            return Ok(()); // host closed the link
        }
        rx_buf.extend_from_slice(&chunk[..n]);
        loop {
            // Resynchronise on the start-of-frame byte, like rtl/host_uart.sv.
            match rx_buf.iter().position(|&b| b == SOF_HOST) {
                None => {
                    rx_buf.clear();
                    break;
                }
                Some(i) => {
                    rx_buf.drain(..i);
                }
            }
            if rx_buf.len() < 2 {
                break;
            }
            let cmd = rx_buf[1];
            let plen = match cmd {
                CMD_JOB => JOB_PAYLOAD_LEN,
                CMD_STOP | CMD_STATUS | CMD_PING => 0,
                _ => {
                    sh.send(&dev_frame(T_ACK, &[cmd, ACK_UNKNOWN_CMD]));
                    rx_buf.drain(..2);
                    continue;
                }
            };
            if rx_buf.len() < 3 + plen {
                break;
            }
            let body: Vec<u8> = rx_buf[1..2 + plen].to_vec();
            let crc = rx_buf[2 + plen];
            rx_buf.drain(..3 + plen);
            if crc8(&body) != crc {
                sh.send(&dev_frame(T_ACK, &[cmd, ACK_BAD_CRC]));
                continue;
            }
            match cmd {
                CMD_JOB => {
                    let p = &body[1..];
                    let be = |r: std::ops::Range<usize>| u64::from_be_bytes(p[r].try_into().unwrap());
                    let (ts, hdr_t, cmp_t, start) = (be(1..9), be(105..113), be(113..121), be(121..129));
                    let header = header_bytes(ts, &p[9..41], &p[41..73], &p[73..105], 0, hdr_t);
                    job_id = p[0];
                    let gen = sh.gen.load(Ordering::Acquire) + 1;
                    *sh.job.write().unwrap() = Some(Arc::new(Job {
                        id: job_id,
                        gen,
                        work: Work::new(&header, cmp_t),
                        start_nonce: start,
                    }));
                    for c in &sh.counters {
                        c.store(0, Ordering::Relaxed);
                    }
                    sh.running.store(true, Ordering::Release);
                    sh.gen.store(gen, Ordering::Release);
                    sh.send(&dev_frame(T_ACK, &[cmd, ACK_OK]));
                }
                CMD_STOP => {
                    sh.running.store(false, Ordering::Release);
                    sh.gen.fetch_add(1, Ordering::AcqRel);
                    sh.send(&dev_frame(T_ACK, &[cmd, ACK_OK]));
                }
                CMD_STATUS => {
                    let total: u64 = sh.counters.iter().map(|c| c.load(Ordering::Relaxed)).sum();
                    let mut p = [0u8; 9];
                    p[0] = job_id;
                    p[1] = sh.running.load(Ordering::Acquire) as u8;
                    p[2..9].copy_from_slice(&total.to_be_bytes()[1..8]);
                    sh.send(&dev_frame(T_STATUS, &p));
                }
                _ => {
                    let n = threads.min(255) as u8;
                    sh.send(&dev_frame(T_INFO, &[PROTOCOL_VERSION, ENGINE_SOFTWARE, n]));
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Self-test, benchmark, scan
// ---------------------------------------------------------------------------

/// Checks the compression function. The genesis block and the comparison
/// with the Python model are done by host/test_native.py through --scan.
fn selftest() -> bool {
    // "abc" through the raw compression function.
    let mut b = [0u8; 64];
    b[0..3].copy_from_slice(b"abc");
    b[3] = 0x80;
    b[63] = 24;
    let mut s = SHA256_IV;
    sha2::compress256(&mut s, &[*Block::from_slice(&b)]);
    let ok_abc = digest_hex(&s) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    println!("{} sha256(\"abc\")", if ok_abc { "ok  " } else { "FAIL" });
    ok_abc
}

fn bench(threads: usize, seconds: f64) {
    let zero = [0u8; 32];
    let hdr = header_bytes(1_778_976_000, &zero, &zero, &zero, 0, 0x0000_00FF_FFFF_FFFF);
    let work = Arc::new(Work::new(&hdr, 0)); // target 0: practically never reports
    let stop = Arc::new(AtomicBool::new(false));
    let t0 = Instant::now();
    let handles: Vec<_> = (0..threads)
        .map(|c| {
            let (work, stop) = (work.clone(), stop.clone());
            thread::spawn(move || {
                let b3 = block3();
                let mut b2 = *Block::from_slice(&work.block2);
                let mut nonce = (c as u64) << 56;
                let mut done = 0u64;
                let mut sink = 0u64;
                while !stop.load(Ordering::Relaxed) {
                    for _ in 0..BATCH {
                        sink ^= prefix(&work.state(&mut b2, &b3, nonce));
                        nonce += 1;
                    }
                    done += BATCH;
                }
                std::hint::black_box(sink);
                done
            })
        })
        .collect();
    thread::sleep(Duration::from_secs_f64(seconds));
    stop.store(true, Ordering::Relaxed);
    let total: u64 = handles.into_iter().map(|h| h.join().unwrap()).sum();
    let dt = t0.elapsed().as_secs_f64();
    println!(
        "{} thread(s): {:.2} MH/s ({} hashes in {:.2} s, sha-ni: {})",
        threads,
        total as f64 / dt / 1e6,
        total,
        dt,
        sha_ext()
    );
}

fn sha_ext() -> &'static str {
    #[cfg(any(target_arch = "x86_64", target_arch = "x86"))]
    {
        if std::is_x86_feature_detected!("sha") {
            return "yes";
        }
        return "no";
    }
    #[allow(unreachable_code)]
    "n/a"
}

fn scan(header_hex: &str, start: u64, count: u64, target: u64) -> Result<(), String> {
    let h = hex_decode(header_hex).filter(|v| v.len() == 120).ok_or("header must be 240 hex chars")?;
    let mut hdr = [0u8; 120];
    hdr.copy_from_slice(&h);
    let work = Work::new(&hdr, target);
    let b3 = block3();
    let mut b2 = *Block::from_slice(&work.block2);
    let out = io::stdout();
    let mut out = out.lock();
    for i in 0..count {
        let n = start.wrapping_add(i);
        let s = work.state(&mut b2, &b3, n);
        if prefix(&s) <= target {
            writeln!(out, "{:016x} {}", n, digest_hex(&s)).map_err(|e| e.to_string())?;
        }
    }
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mut threads = thread::available_parallelism().map(|n| n.get()).unwrap_or(1);
    let mut seconds = 5.0;
    let mut i = 0;
    let mut mode = "device";
    let mut rest: Vec<String> = Vec::new();
    while i < args.len() {
        match args[i].as_str() {
            "--threads" | "-t" => {
                i += 1;
                threads = args.get(i).and_then(|v| v.parse().ok()).filter(|&n| n > 0).unwrap_or(threads);
            }
            "--seconds" => {
                i += 1;
                seconds = args.get(i).and_then(|v| v.parse().ok()).unwrap_or(seconds);
            }
            "--selftest" => mode = "selftest",
            "--bench" => mode = "bench",
            "--scan" => mode = "scan",
            "-h" | "--help" => mode = "help",
            other => rest.push(other.to_string()),
        }
        i += 1;
    }
    let code = match mode {
        "selftest" => {
            if selftest() {
                0
            } else {
                1
            }
        }
        "bench" => {
            bench(threads, seconds);
            0
        }
        "scan" => {
            let parse = |s: &String| u64::from_str_radix(s.trim_start_matches("0x"), 16).ok();
            let r = (|| {
                if rest.len() != 4 {
                    return Err("usage: --scan HEADER_HEX START_HEX COUNT_HEX TARGET_HEX".to_string());
                }
                let (s, c, t) = (
                    parse(&rest[1]).ok_or("bad START")?,
                    parse(&rest[2]).ok_or("bad COUNT")?,
                    parse(&rest[3]).ok_or("bad TARGET")?,
                );
                scan(&rest[0], s, c, t)
            })();
            match r {
                Ok(()) => 0,
                Err(e) => {
                    eprintln!("{}", e);
                    2
                }
            }
        }
        "help" => {
            println!("{}", HELP);
            0
        }
        _ => match device_mode(threads) {
            Ok(()) => 0,
            Err(e) => {
                eprintln!("io error: {}", e);
                1
            }
        },
    };
    std::process::exit(code);
}

const HELP: &str = "qbtc-softminer - CPU stand-in for the QBTC miner hardware

  qbtc-softminer [--threads N]          speak the device protocol on stdin/stdout
  qbtc-softminer --selftest
  qbtc-softminer --bench [--threads N] [--seconds S]
  qbtc-softminer --scan HEADER_HEX START_HEX COUNT_HEX TARGET_HEX

Normally started by the host:  python host/qbtc_miner.py --native --pool HOST:PORT --address ...";
