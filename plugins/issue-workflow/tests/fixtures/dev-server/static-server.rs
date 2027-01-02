//! The static file server of tests/test-dev-server.sh. The test compiles this one file with `rustc`;
//! it uses the standard library only.
//!
//!   static-server free-port      prints a port on 127.0.0.1 that nothing listens on
//!   static-server serve <port>   serves the current directory on 127.0.0.1:<port> until it is stopped
use std::io::{BufRead, BufReader, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Component, Path, PathBuf};
use std::time::Duration;
use std::{env, fs, process, thread};

fn usage() -> ! {
    eprintln!("usage: static-server free-port | serve <port>");
    process::exit(64);
}

fn content_type(file: &Path) -> &'static str {
    match file.extension().and_then(|e| e.to_str()).unwrap_or("") {
        "html" | "htm" => "text/html; charset=utf-8",
        "css" => "text/css; charset=utf-8",
        "js" | "mjs" => "text/javascript; charset=utf-8",
        "json" => "application/json",
        "svg" => "image/svg+xml",
        "txt" | "md" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

/// The file a request path names below `root`; `None` for a path that would leave it.
fn target(root: &Path, request_path: &str) -> Option<PathBuf> {
    let path = request_path.split(['?', '#']).next().unwrap_or("");
    let mut file = root.to_path_buf();
    for part in Path::new(path.trim_start_matches('/')).components() {
        match part {
            Component::Normal(name) => file.push(name),
            Component::CurDir => {}
            _ => return None,
        }
    }
    if file.is_dir() {
        file.push("index.html");
    }
    Some(file)
}

fn respond(stream: &mut TcpStream, status: &str, kind: &str, body: &[u8], with_body: bool) {
    let head = format!("HTTP/1.1 {status}\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len());
    let _ = stream.write_all(head.as_bytes());
    if with_body {
        let _ = stream.write_all(body);
    }
    let _ = stream.flush();
}

fn handle(mut stream: TcpStream, root: &Path) {
    // A client that connects and says nothing must not hold a thread for good.
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let Ok(read_half) = stream.try_clone() else { return };
    let mut reader = BufReader::new(read_half);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line).unwrap_or(0) == 0 {
        return;
    }
    // The headers are read to their end and not used.
    loop {
        let mut header = String::new();
        match reader.read_line(&mut header) {
            Ok(length) if length > 2 => {}
            _ => break,
        }
    }
    let mut words = request_line.split_whitespace();
    let (method, path) = (words.next().unwrap_or(""), words.next().unwrap_or(""));
    if method != "GET" && method != "HEAD" {
        return respond(&mut stream, "405 Method Not Allowed", "text/plain; charset=utf-8", b"method not allowed\n", true);
    }
    match target(root, path).and_then(|file| fs::read(&file).ok().map(|body| (file, body))) {
        Some((file, body)) => respond(&mut stream, "200 OK", content_type(&file), &body, method == "GET"),
        None => respond(&mut stream, "404 Not Found", "text/plain; charset=utf-8", b"not found\n", method == "GET"),
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["free-port"] => match TcpListener::bind(("127.0.0.1", 0)).and_then(|listener| listener.local_addr()) {
            Ok(address) => println!("{}", address.port()),
            Err(error) => {
                eprintln!("static-server: no free port: {error}");
                process::exit(1);
            }
        },
        ["serve", port] => {
            let Ok(port) = port.parse::<u16>() else { usage() };
            let root = env::current_dir().unwrap_or_else(|_| PathBuf::from("."));
            let listener = TcpListener::bind(("127.0.0.1", port)).unwrap_or_else(|error| {
                eprintln!("static-server: cannot listen on 127.0.0.1:{port}: {error}");
                process::exit(1);
            });
            eprintln!("static-server: serving {} on http://127.0.0.1:{port}/", root.display());
            for stream in listener.incoming().flatten() {
                let root = root.clone();
                thread::spawn(move || handle(stream, &root));
            }
        }
        _ => usage(),
    }
}
