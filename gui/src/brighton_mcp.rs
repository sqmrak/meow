use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::unix::fs::{DirBuilderExt, FileTypeExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

pub(super) struct Monitor {
    listener: UnixListener,
    path: PathBuf,
}

impl Monitor {
    pub(super) fn bind(data: &Path) -> io::Result<Self> {
        let directory = data.join("mcp");
        match DirBuilder::new().mode(0o700).create(&directory) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }
        let metadata = fs::symlink_metadata(&directory)?;
        if !metadata.is_dir() || metadata.permissions().mode() & 0o077 != 0 {
            return Err(io::Error::other("expected a private mcp directory"));
        }
        let path = directory.join("control.sock");
        // the gui holds the disk lock, so a socket left here is from an old session
        match fs::symlink_metadata(&path) {
            Ok(metadata) if metadata.file_type().is_socket() => fs::remove_file(&path)?,
            Ok(_) => return Err(io::Error::other("expected a unix socket")),
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
        }
        let monitor = Self {
            listener: UnixListener::bind(&path)?,
            path,
        };
        monitor.listener.set_nonblocking(true)?;
        Ok(monitor)
    }

    pub(super) fn serve(
        &self,
        port: u16,
        frame: &Mutex<Option<Arc<Vec<u8>>>>,
        stopped: mpsc::Receiver<()>,
    ) {
        loop {
            match self.listener.accept() {
                Ok((stream, _)) => {
                    if let Err(error) = Self::reply(stream, port, frame) {
                        eprintln!("Brighton mcp request: {error}");
                    }
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {}
                Err(error) => {
                    eprintln!("Brighton mcp socket: {error}");
                    break;
                }
            }
            if !matches!(
                stopped.recv_timeout(Duration::from_millis(50)),
                Err(mpsc::RecvTimeoutError::Timeout)
            ) {
                break;
            }
        }
    }

    fn reply(
        mut stream: UnixStream,
        port: u16,
        frame: &Mutex<Option<Arc<Vec<u8>>>>,
    ) -> io::Result<()> {
        let timeout = Some(Duration::from_secs(1));
        stream.set_read_timeout(timeout)?;
        stream.set_write_timeout(timeout)?;
        let mut request = [0];
        stream.read_exact(&mut request)?;
        match request[0] {
            b's' => stream.write_all(&port.to_le_bytes()),
            b'f' => {
                let latest = frame
                    .lock()
                    .map_err(|_| io::Error::other("frame lock"))?
                    .clone();
                if let Some(bytes) = latest {
                    stream.write_all(&bytes)?;
                }
                Ok(())
            }
            _ => Err(io::Error::other("unknown monitor request")),
        }
    }
}

impl Drop for Monitor {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_file(&self.path) {
            eprintln!("Brighton mcp socket cleanup: {error}");
        }
    }
}
