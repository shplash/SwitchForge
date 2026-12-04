use std::any::Any;
use std::ffi::{CStr, c_char};
use std::mem::{ManuallyDrop, align_of};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::ptr;
use std::slice;

pub const MAX_MODULE_BYTES: usize = 512 * 1024 * 1024;
pub const UPSTREAM_REVISION: &str = "5b8d815c0b4accc63c4591e141caa2b667b31421";

macro_rules! result_type {
    ($($field:ident, $length:ident);+ $(;)?) => {
        #[repr(C)]
        pub struct SFX18Result {
            $(pub $field: *mut u8, pub $length: usize,)+
        }

        impl Default for SFX18Result {
            fn default() -> Self {
                Self { $($field: ptr::null_mut(), $length: 0,)+ }
            }
        }

        impl SFX18Result {
            unsafe fn release(&mut self) {
                $(if !self.$field.is_null() {
                    unsafe {
                        drop(Box::from_raw(ptr::slice_from_raw_parts_mut(self.$field, self.$length)));
                    }
                })+
                *self = Self::default();
            }
        }
    };
}

result_type! {
    patched, patched_len;
    fixups, fixups_len;
    gates, gates_len;
    sites, sites_len;
    cuts, cuts_len;
    changed, changed_len;
    obs, obs_len;
    match_tsv, match_tsv_len;
    build_src, build_src_len;
    log, log_len;
    error, error_len;
}

struct PendingResult(SFX18Result);

impl PendingResult {
    fn new() -> Self {
        Self(SFX18Result::default())
    }

    fn into_result(self) -> SFX18Result {
        let this = ManuallyDrop::new(self);
        unsafe { ptr::read(&this.0) }
    }
}

impl Drop for PendingResult {
    fn drop(&mut self) {
        unsafe { self.0.release(); }
    }
}

fn buffer(bytes: Vec<u8>) -> (*mut u8, usize) {
    if bytes.is_empty() {
        return (ptr::null_mut(), 0);
    }
    let bytes = bytes.into_boxed_slice();
    let length = bytes.len();
    (Box::into_raw(bytes) as *mut u8, length)
}

fn valid_module(name: &str) -> bool {
    matches!(name, "rtld" | "main" | "sdk")
        || name.strip_prefix("subsdk").is_some_and(|n| {
            n.len() == 1 && n.as_bytes()[0].is_ascii_digit()
        })
}

fn validate_input(bytes: &[u8]) -> Result<(), String> {
    if bytes.len() < 0x100 || bytes.len() > MAX_MODULE_BYTES || &bytes[..4] != b"NSO0" {
        return Err("The producer requires an NSO0 file between 256 bytes and 512 MiB.".into());
    }
    let u32_at = |at: usize| {
        u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap()) as u64
    };
    for at in [0x10, 0x20, 0x30] {
        if u32_at(at + 4) + u32_at(at + 8) > MAX_MODULE_BYTES as u64 {
            return Err("An NSO segment exceeds the 512 MiB initialized-image limit.".into());
        }
    }
    Ok(())
}

fn produce(bytes: &[u8], name: &str) -> Result<SFX18Result, String> {
    validate_input(bytes)?;
    let options = ibuilder_rewrite::Options {
        workers: 1,
        game: None,
        games_dirs: Vec::new(),
        py_tools: None,
        ..Default::default()
    };
    let pool = rayon::ThreadPoolBuilder::new()
        .num_threads(1)
        .build()
        .map_err(|e| format!("The serial producer worker could not start: {e}"))?;
    let rewritten = pool
        .install(|| ibuilder_rewrite::rewrite(bytes, name, name, &options))
        .map_err(|e| e.msg)?;
    let ibuilder_rewrite::Rewritten {
        mut image,
        pad_to,
        patch,
        fixups,
        gates,
        sites,
        cuts,
        changed,
        obs,
        match_tsv,
        build_src,
        log,
        ..
    } = rewritten;
    let length = pad_to.checked_add(patch.len())
        .filter(|n| *n >= image.len() && *n <= MAX_MODULE_BYTES)
        .ok_or_else(|| "The producer output exceeds the bounded module buffer.".to_string())?;
    if pad_to < image.len() {
        return Err("The producer returned an invalid image padding boundary.".into());
    }
    image.try_reserve_exact(length - image.len())
        .map_err(|e| format!("The producer output buffer could not be reserved: {e}"))?;
    image.resize(pad_to, 0);
    image.extend_from_slice(&patch);
    drop(patch);
    let mut result = PendingResult::new();
    (result.0.patched, result.0.patched_len) = buffer(image);
    (result.0.fixups, result.0.fixups_len) = buffer(fixups.into_bytes());
    (result.0.gates, result.0.gates_len) = buffer(gates.into_bytes());
    (result.0.sites, result.0.sites_len) = buffer(sites.into_bytes());
    (result.0.cuts, result.0.cuts_len) = buffer(cuts.into_bytes());
    (result.0.changed, result.0.changed_len) = buffer(changed.into_bytes());
    (result.0.obs, result.0.obs_len) = buffer(obs.into_bytes());
    (result.0.match_tsv, result.0.match_tsv_len) = buffer(match_tsv.unwrap_or_default().into_bytes());
    (result.0.build_src, result.0.build_src_len) = buffer(build_src.unwrap_or_default().into_bytes());
    let mut lines = vec![format!("iBuilder {UPSTREAM_REVISION}; serial in-process rewrite; selected profile disabled")];
    lines.extend(log);
    (result.0.log, result.0.log_len) = buffer((lines.join("\n") + "\n").into_bytes());
    Ok(result.into_result())
}

fn panic_message(payload: &(dyn Any + Send)) -> String {
    if let Some(message) = payload.downcast_ref::<String>() {
        format!("The producer panicked: {message}")
    } else if let Some(message) = payload.downcast_ref::<&str>() {
        format!("The producer panicked: {message}")
    } else {
        "The producer panicked without a text payload.".to_string()
    }
}

fn fail(result: &mut SFX18Result, status: i32, message: String) -> i32 {
    (result.error, result.error_len) = buffer(message.into_bytes());
    status
}

fn run_caught<F>(output: &mut SFX18Result, operation: F) -> i32
where
    F: FnOnce() -> Result<SFX18Result, (i32, String)>,
{
    match catch_unwind(AssertUnwindSafe(operation)) {
        Ok(Ok(produced)) => {
            *output = produced;
            0
        }
        Ok(Err((status, message))) => fail(output, status, message),
        Err(payload) => fail(output, 3, panic_message(payload.as_ref())),
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn sf_x18_abi_version() -> u32 {
    1
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sf_x18_rewrite(
    nso: *const u8,
    nso_len: usize,
    module_name: *const c_char,
    result: *mut SFX18Result,
) -> i32 {
    if result.is_null() || (result as usize) % align_of::<SFX18Result>() != 0 {
        return 1;
    }
    unsafe { ptr::write(result, SFX18Result::default()); }
    let output = unsafe { &mut *result };
    run_caught(output, || {
        if nso.is_null() || module_name.is_null() || nso_len < 0x100 || nso_len > MAX_MODULE_BYTES {
            return Err((1, "The producer received missing or invalid NSO input arguments.".into()));
        }
        let name = unsafe { CStr::from_ptr(module_name) }.to_str()
            .map_err(|_| (1, "The module name is not UTF-8.".to_string()))?;
        if !valid_module(name) {
            return Err((1, "The module name must be rtld, main, sdk or subsdk0 through subsdk9.".into()));
        }
        let bytes = unsafe { slice::from_raw_parts(nso, nso_len) };
        produce(bytes, name).map_err(|e| (2, e))
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn sf_x18_free(result: *mut SFX18Result) {
    if result.is_null() || (result as usize) % align_of::<SFX18Result>() != 0 {
        return;
    }
    unsafe { (*result).release(); }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::mem::{align_of, size_of};

    fn assert_output_buffers_empty(result: &SFX18Result) {
        assert!(result.patched.is_null());
        assert_eq!(result.patched_len, 0);
        assert!(result.fixups.is_null());
        assert_eq!(result.fixups_len, 0);
        assert!(result.gates.is_null());
        assert_eq!(result.gates_len, 0);
        assert!(result.sites.is_null());
        assert_eq!(result.sites_len, 0);
        assert!(result.cuts.is_null());
        assert_eq!(result.cuts_len, 0);
        assert!(result.changed.is_null());
        assert_eq!(result.changed_len, 0);
        assert!(result.obs.is_null());
        assert_eq!(result.obs_len, 0);
        assert!(result.match_tsv.is_null());
        assert_eq!(result.match_tsv_len, 0);
        assert!(result.build_src.is_null());
        assert_eq!(result.build_src_len, 0);
        assert!(result.log.is_null());
        assert_eq!(result.log_len, 0);
    }

    fn assert_empty(result: &SFX18Result) {
        assert_output_buffers_empty(result);
        assert!(result.error.is_null());
        assert_eq!(result.error_len, 0);
    }

    fn error_text(result: &SFX18Result) -> String {
        assert!(!result.error.is_null());
        assert!(result.error_len > 0);
        unsafe {
            String::from_utf8_lossy(slice::from_raw_parts(result.error, result.error_len)).into_owned()
        }
    }

    #[test]
    fn abi_layout_matches_the_pointer_length_pairs_in_the_header() {
        assert_eq!(align_of::<SFX18Result>(), align_of::<usize>());
        assert_eq!(size_of::<SFX18Result>(), 22 * size_of::<usize>());
    }

    #[test]
    fn rewrite_rejects_null_and_invalid_inputs_with_error_only_results() {
        let name = CString::new("main").unwrap();
        let mut result = SFX18Result::default();
        let status = unsafe { sf_x18_rewrite(ptr::null(), 0, name.as_ptr(), &mut result) };
        assert_eq!(status, 1);
        assert!(error_text(&result).contains("invalid NSO input"));
        assert_output_buffers_empty(&result);
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);

        let input = [0u8; 0x100];
        let status = unsafe { sf_x18_rewrite(input.as_ptr(), input.len(), ptr::null(), &mut result) };
        assert_eq!(status, 1);
        assert!(error_text(&result).contains("invalid NSO input"));
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);

        let invalid_name = CString::new("../main").unwrap();
        let status = unsafe { sf_x18_rewrite(input.as_ptr(), input.len(), invalid_name.as_ptr(), &mut result) };
        assert_eq!(status, 1);
        assert!(error_text(&result).contains("module name"));
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
    }

    #[test]
    fn rewrite_reports_malformed_nso_as_rewrite_failure_and_free_resets() {
        let mut input = [0u8; 0x100];
        input[..4].copy_from_slice(b"NOPE");
        let name = CString::new("main").unwrap();
        let mut result = SFX18Result::default();
        let status = unsafe { sf_x18_rewrite(input.as_ptr(), input.len(), name.as_ptr(), &mut result) };
        assert_eq!(status, 2);
        assert!(error_text(&result).contains("NSO0"));
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
    }

    #[test]
    fn caught_panic_becomes_status_three_with_a_freeable_error_only_result() {
        let mut result = SFX18Result::default();
        let status = run_caught(&mut result, || -> Result<SFX18Result, (i32, String)> {
            panic!("controlled producer panic")
        });
        assert_eq!(status, 3);
        assert!(error_text(&result).contains("controlled producer panic"));
        assert_output_buffers_empty(&result);
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
    }

    #[test]
    fn free_releases_and_resets_every_buffer_and_is_idempotent() {
        let mut result = SFX18Result::default();
        (result.patched, result.patched_len) = buffer(vec![1]);
        (result.fixups, result.fixups_len) = buffer(vec![2]);
        (result.gates, result.gates_len) = buffer(vec![3]);
        (result.sites, result.sites_len) = buffer(vec![4]);
        (result.cuts, result.cuts_len) = buffer(vec![5]);
        (result.changed, result.changed_len) = buffer(vec![6]);
        (result.obs, result.obs_len) = buffer(vec![7]);
        (result.match_tsv, result.match_tsv_len) = buffer(vec![8]);
        (result.build_src, result.build_src_len) = buffer(vec![9]);
        (result.log, result.log_len) = buffer(vec![10]);
        (result.error, result.error_len) = buffer(vec![11]);
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
        unsafe { sf_x18_free(&mut result); }
        assert_empty(&result);
    }

    #[test]
    fn rewrite_and_free_reject_misaligned_result_pointers() {
        let mut storage = [0u8; size_of::<SFX18Result>() + align_of::<SFX18Result>()];
        let base = storage.as_mut_ptr();
        let aligned_offset = (align_of::<SFX18Result>() - base as usize % align_of::<SFX18Result>())
            % align_of::<SFX18Result>();
        let misaligned = unsafe { base.add(aligned_offset + 1).cast::<SFX18Result>() };
        assert_eq!(unsafe { sf_x18_rewrite(ptr::null(), 0, ptr::null(), ptr::null_mut()) }, 1);
        assert_eq!(unsafe { sf_x18_rewrite(ptr::null(), 0, ptr::null(), misaligned) }, 1);
        unsafe { sf_x18_free(misaligned); }
        unsafe { sf_x18_free(ptr::null_mut()); }
    }

    #[test]
    fn module_names_are_restricted_to_single_component_names() {
        for name in ["rtld", "main", "sdk", "subsdk0", "subsdk9"] {
            assert!(valid_module(name), "{name}");
        }
        for name in ["", "subsdk", "subsdk10", "subsdkx", "main/../sdk", "MAIN"] {
            assert!(!valid_module(name), "{name}");
        }
    }
}
