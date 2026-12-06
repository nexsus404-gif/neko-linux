use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use walkdir::WalkDir;
use zonex::allocator::FileBlockDevice;
use zonex::disk_format::BLOCK_SIZE;
use zonex::fs::{ZonexFs, ROOT_INODE};

fn usage() -> ! {
    eprintln!("usage: zonex-populate <zonex-image> <staging-dir>");
    std::process::exit(2);
}

fn ensure_dir(fs: &ZonexFs<FileBlockDevice>, path: &str) -> Result<u64, zonex::fs::FsError> {
    if path == "/" || path.is_empty() {
        return Ok(ROOT_INODE);
    }
    let mut cur = ROOT_INODE;
    for part in path.split('/').filter(|p| !p.is_empty()) {
        match fs.lookup(cur, part) {
            Ok(id) => {
                let ino = fs.getattr(id)?;
                if (ino.mode & 0o170000) != 0o040000 {
                    return Err(zonex::fs::FsError::NotDir);
                }
                cur = id;
            }
            Err(zonex::fs::FsError::NotFound) => {
                cur = fs.mkdir(cur, part)?;
            }
            Err(e) => return Err(e),
        }
    }
    Ok(cur)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() != 3 {
        usage();
    }
    let image = PathBuf::from(&args[1]);
    let staging = PathBuf::from(&args[2]);
    if !staging.is_dir() {
        eprintln!("zonex-populate: staging dir not found: {}", staging.display());
        std::process::exit(2);
    }

    let dev = FileBlockDevice::open(&image, BLOCK_SIZE).unwrap_or_else(|e| {
        eprintln!("zonex-populate: open {}: {e}", image.display());
        std::process::exit(1);
    });
    let fs = ZonexFs::mount(Arc::new(dev)).unwrap_or_else(|e| {
        eprintln!("zonex-populate: mount {}: {e}", image.display());
        std::process::exit(1);
    });

    // Create directories first (sorted for determinism)
    let mut entries: Vec<_> = WalkDir::new(&staging).follow_links(false).into_iter().filter_map(|e| e.ok()).collect();
    entries.sort_by(|a, b| a.path().cmp(b.path()));

    for ent in &entries {
        let rel = match ent.path().strip_prefix(&staging) {
            Ok(r) => r,
            Err(_) => continue,
        };
        if rel.as_os_str().is_empty() { continue; }
        let rel_str = format!("/{}", rel.to_string_lossy());
        let meta = match ent.metadata() {
            Ok(m) => m,
            Err(e) => { eprintln!("zonex-populate: stat {}: {e}", ent.path().display()); std::process::exit(1); }
        };

        if meta.is_dir() {
            ensure_dir(&fs, &rel_str).unwrap_or_else(|e| {
                eprintln!("zonex-populate: mkdir {}: {e:?}", rel_str); std::process::exit(1);
            });
            continue;
        }

        let parent_path = Path::new(&rel_str).parent().map(|p| p.to_string_lossy().to_string()).unwrap_or_else(|| "/".into());
        let name = Path::new(&rel_str).file_name().unwrap().to_string_lossy().to_string();
        let parent_id = ensure_dir(&fs, &parent_path).unwrap_or_else(|e| {
            eprintln!("zonex-populate: ensure parent {}: {e:?}", parent_path); std::process::exit(1);
        });

        // Remove existing entry if present (rebuild)
        if let Ok(existing) = fs.lookup(parent_id, &name) {
            let _ = fs.unlink(parent_id, &name);
            let _ = existing;
        }

        let ftype = meta.file_type();
        if ftype.is_symlink() {
            let target = fs::read_link(ent.path()).unwrap_or_else(|e| {
                eprintln!("zonex-populate: readlink {}: {e}", ent.path().display()); std::process::exit(1);
            });
            fs.symlink(parent_id, &name, &target.to_string_lossy()).unwrap_or_else(|e| {
                eprintln!("zonex-populate: symlink {} -> {}: {e:?}", rel_str, target.display()); std::process::exit(1);
            });
            println!("  SYM  {} -> {}", rel_str, target.display());
        } else if meta.is_file() {
            let mode = (meta.permissions().mode() & 0o7777) as u16;
            let data = fs::read(ent.path()).unwrap_or_else(|e| {
                eprintln!("zonex-populate: read {}: {e}", ent.path().display()); std::process::exit(1);
            });
            // For boot artifacts, force NOCOMP_ALIGNED by creating with a .bin
            // temp name (triggers raw extension) then renaming to the final name.
            let force_raw = rel_str.starts_with("/boot/")
                && (name.contains("vmlinuz") || name.contains("initramfs") || name.ends_with(".img") || name.ends_with(".efi"));
            let create_name = if force_raw && !name.ends_with(".bin") {
                format!("{}.bin", name)
            } else {
                name.clone()
            };
            let id = fs.create_file(parent_id, &create_name, mode).unwrap_or_else(|e| {
                eprintln!("zonex-populate: create {}: {e:?}", rel_str); std::process::exit(1);
            });
            if !data.is_empty() {
                let mut off: u64 = 0;
                for chunk in data.chunks(1024 * 1024) {
                    fs.write(id, off, chunk, &create_name).unwrap_or_else(|e| {
                        eprintln!("zonex-populate: write {} at {}: {e:?}", rel_str, off); std::process::exit(1);
                    });
                    off += chunk.len() as u64;
                }
            }
            let _ = fs.chmod(id, mode as u32);
            let _ = fs.fsync(id);
            if create_name != name {
                fs.rename(parent_id, &create_name, parent_id, &name).unwrap_or_else(|e| {
                    eprintln!("zonex-populate: rename {} -> {}: {e:?}", create_name, name); std::process::exit(1);
                });
            }
            println!("  FILE {} ({} bytes, mode {:o}{})", rel_str, data.len(), mode, if force_raw { ", raw-aligned" } else { "" });
        }
    }

    fs.fsync(ROOT_INODE).unwrap_or_else(|e| {
        eprintln!("zonex-populate: fsync root: {e:?}"); std::process::exit(1);
    });
    println!("zonex-populate: done");
}
