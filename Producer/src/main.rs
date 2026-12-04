use std::ffi::CString;
use std::fs;
use std::io::Read;
use std::path::PathBuf;
use std::slice;
use switchforge_x18::{MAX_MODULE_BYTES, SFX18Result, UPSTREAM_REVISION, sf_x18_free, sf_x18_rewrite};

unsafe fn bytes<'a>(pointer: *const u8, length: usize) -> &'a [u8] {
    if length == 0 { &[] } else { unsafe { slice::from_raw_parts(pointer, length) } }
}

fn run() -> Result<(), String> {
    let arguments: Vec<_> = std::env::args_os().skip(1).collect();
    if arguments.len() == 1 && arguments[0] == "--version" {
        println!("switchforge-x18 ABI 1; iBuilder {UPSTREAM_REVISION}");
        return Ok(());
    }
    if arguments.len() != 3 {
        return Err("Usage: sf-x18-producer SOURCE.nso OUTPUT_DIRECTORY MODULE".into());
    }
    let source = PathBuf::from(&arguments[0]);
    let destination = PathBuf::from(&arguments[1]);
    let module = arguments[2].to_str().ok_or("The module name is not UTF-8.")?;
    let module_c = CString::new(module).map_err(|_| "The module name contains a null byte.")?;
    if destination.exists() {
        return Err(format!("The output directory already exists: {}", destination.display()));
    }
    let file = fs::File::open(&source).map_err(|e| format!("{}: {e}", source.display()))?;
    let metadata = file.metadata().map_err(|e| e.to_string())?;
    if !metadata.is_file() || metadata.len() > MAX_MODULE_BYTES as u64 {
        return Err("The input must be a regular NSO file no larger than 512 MiB.".into());
    }
    let mut input = Vec::new();
    input.try_reserve_exact(metadata.len() as usize).map_err(|e| format!("The input buffer could not be reserved: {e}"))?;
    file.take(MAX_MODULE_BYTES as u64 + 1).read_to_end(&mut input).map_err(|e| e.to_string())?;
    if input.len() > MAX_MODULE_BYTES {
        return Err("The input grew beyond the 512 MiB limit while being read.".into());
    }
    let mut result = SFX18Result::default();
    let status = unsafe { sf_x18_rewrite(input.as_ptr(), input.len(), module_c.as_ptr(), &mut result) };
    let outcome = (|| {
        if status != 0 {
            let message = unsafe { bytes(result.error, result.error_len) };
            return Err(format!("Producer status {status}: {}", String::from_utf8_lossy(message)));
        }
        if destination.exists() {
            return Err(format!("The output directory already exists: {}", destination.display()));
        }
        let parent = destination.parent().filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| std::path::Path::new("."));
        fs::create_dir_all(parent).map_err(|e| e.to_string())?;
        let staging = parent.join(format!(".sf-x18-{}", std::process::id()));
        fs::create_dir(&staging).map_err(|e| format!("{}: {e}", staging.display()))?;
        let publication = (|| {
            let outputs = [
                ("patched.bin", result.patched, result.patched_len, true),
                ("fixups.tsv", result.fixups, result.fixups_len, true),
                ("gates.tsv", result.gates, result.gates_len, true),
                ("sites.tsv", result.sites, result.sites_len, false),
                ("cuts.tsv", result.cuts, result.cuts_len, false),
                ("changed.tsv", result.changed, result.changed_len, false),
                ("obs.tsv", result.obs, result.obs_len, false),
                ("match.tsv", result.match_tsv, result.match_tsv_len, false),
                ("producer.log", result.log, result.log_len, false),
            ];
            for (suffix, pointer, length, required) in outputs {
                if required || length > 0 {
                    fs::write(staging.join(format!("{module}.{suffix}")), unsafe { bytes(pointer, length) })
                        .map_err(|e| e.to_string())?;
                }
            }
            if result.build_src_len > 0 {
                fs::write(staging.join("build_src.sha256"), unsafe { bytes(result.build_src, result.build_src_len) })
                    .map_err(|e| e.to_string())?;
            }
            fs::rename(&staging, &destination).map_err(|e| e.to_string())?;
            println!("{module}: {} bytes; {}", result.patched_len, destination.display());
            Ok(())
        })();
        if publication.is_err() {
            let _ = fs::remove_dir_all(&staging);
        }
        publication
    })();
    unsafe { sf_x18_free(&mut result); }
    outcome
}

fn main() {
    if let Err(message) = run() {
        eprintln!("{message}");
        std::process::exit(1);
    }
}
