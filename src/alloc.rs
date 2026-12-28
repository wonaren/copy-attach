use std::alloc::{GlobalAlloc, Layout, System};

#[cfg(target_os = "macos")]
mod large_pages {
    use super::{GlobalAlloc, Layout, System};
    use std::ffi::c_void;

    const LARGE_THRESHOLD: usize = 1 << 20;
    const MAP_ALIGN_LIMIT: usize = 4096;
    const ALLOC_GRANULARITY: usize = 16 * 1024;
    const PROT_READ_WRITE: i32 = 0x1 | 0x2;
    const MAP_PRIVATE_ANONYMOUS: i32 = 0x0002 | 0x1000;

    extern "C" {
        fn mmap(
            addr: *mut c_void,
            len: usize,
            prot: i32,
            flags: i32,
            fd: i32,
            offset: i64,
        ) -> *mut c_void;
        fn munmap(addr: *mut c_void, len: usize) -> i32;
    }

    pub(crate) struct LargePageAlloc;

    fn uses_mmap(layout: Layout) -> bool {
        layout.size() >= LARGE_THRESHOLD && layout.align() <= MAP_ALIGN_LIMIT
    }

    fn mapped_len(size: usize) -> usize {
        (size + ALLOC_GRANULARITY - 1) & !(ALLOC_GRANULARITY - 1)
    }

    unsafe fn map_large(layout: Layout) -> *mut u8 {
        let ptr = mmap(
            std::ptr::null_mut(),
            mapped_len(layout.size()),
            PROT_READ_WRITE,
            MAP_PRIVATE_ANONYMOUS,
            -1,
            0,
        );
        if ptr as isize == -1 {
            std::ptr::null_mut()
        } else {
            ptr as *mut u8
        }
    }

    unsafe fn unmap_large(ptr: *mut u8, layout: Layout) {
        munmap(ptr as *mut c_void, mapped_len(layout.size()));
    }

    unsafe impl GlobalAlloc for LargePageAlloc {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            if uses_mmap(layout) {
                map_large(layout)
            } else {
                System.alloc(layout)
            }
        }

        unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
            if uses_mmap(layout) {
                map_large(layout)
            } else {
                System.alloc_zeroed(layout)
            }
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            if uses_mmap(layout) {
                unmap_large(ptr, layout);
            } else {
                System.dealloc(ptr, layout);
            }
        }

        unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
            let new_layout = Layout::from_size_align_unchecked(new_size, layout.align());
            let copy_len = layout.size().min(new_size);
            match (uses_mmap(layout), uses_mmap(new_layout)) {
                (false, false) => System.realloc(ptr, layout, new_size),
                (true, true) => {
                    let fresh = map_large(new_layout);
                    if fresh.is_null() {
                        return std::ptr::null_mut();
                    }
                    std::ptr::copy_nonoverlapping(ptr, fresh, copy_len);
                    unmap_large(ptr, layout);
                    fresh
                }
                (true, false) => {
                    let fresh = System.alloc(new_layout);
                    if fresh.is_null() {
                        return std::ptr::null_mut();
                    }
                    std::ptr::copy_nonoverlapping(ptr, fresh, copy_len);
                    unmap_large(ptr, layout);
                    fresh
                }
                (false, true) => {
                    let fresh = map_large(new_layout);
                    if fresh.is_null() {
                        return std::ptr::null_mut();
                    }
                    std::ptr::copy_nonoverlapping(ptr, fresh, copy_len);
                    System.dealloc(ptr, layout);
                    fresh
                }
            }
        }
    }
}

#[cfg(target_os = "macos")]
#[global_allocator]
static GLOBAL_ALLOCATOR: large_pages::LargePageAlloc = large_pages::LargePageAlloc;

mod sqlite_allocator {
    use std::ffi::{c_int, c_void};
    use std::sync::OnceLock;
    use rusqlite::ffi;

    const LARGE_THRESHOLD: usize = 1 << 20;

    struct MethodsHolder(ffi::sqlite3_mem_methods);
    unsafe impl Send for MethodsHolder {}
    unsafe impl Sync for MethodsHolder {}

    static OLD_METHODS: OnceLock<MethodsHolder> = OnceLock::new();
    static HOOK_RESULT: OnceLock<bool> = OnceLock::new();

    fn old_methods() -> Option<&'static ffi::sqlite3_mem_methods> {
        OLD_METHODS.get().map(|holder| &holder.0)
    }

    fn block_size(ptr: *mut c_void, requested: c_int) -> usize {
        let Some(old) = old_methods() else { return 0 };
        let measured = old.xSize.map(|size| unsafe { size(ptr) }).unwrap_or(requested);
        measured.max(0) as usize
    }

    unsafe extern "C" fn hook_malloc(size: c_int) -> *mut c_void {
        if size <= 0 {
            return std::ptr::null_mut();
        }
        let Some(old) = old_methods() else { return std::ptr::null_mut() };
        let Some(malloc) = old.xMalloc else { return std::ptr::null_mut() };
        let ptr = malloc(size);
        if ptr.is_null() {
            return std::ptr::null_mut();
        }
        let actual = block_size(ptr, size);
        if actual >= LARGE_THRESHOLD && !crate::backend::claim_pages(ptr as *const u8, actual) {
            if let Some(free) = old.xFree {
                free(ptr);
            }
            return std::ptr::null_mut();
        }
        ptr
    }

    unsafe extern "C" fn hook_free(ptr: *mut c_void) {
        let Some(old) = old_methods() else { return };
        if !ptr.is_null() {
            let actual = block_size(ptr, 0);
            if actual >= LARGE_THRESHOLD {
                crate::backend::mark_pages_reusable(ptr as *const u8, actual);
            }
        }
        if let Some(free) = old.xFree {
            free(ptr);
        }
    }

    unsafe extern "C" fn hook_realloc(ptr: *mut c_void, new_size: c_int) -> *mut c_void {
        if ptr.is_null() {
            return hook_malloc(new_size);
        }
        if new_size <= 0 {
            hook_free(ptr);
            return std::ptr::null_mut();
        }
        let Some(old) = old_methods() else { return std::ptr::null_mut() };
        let old_size = block_size(ptr, 0);
        let new_len = new_size as usize;
        if old_size < LARGE_THRESHOLD && new_len < LARGE_THRESHOLD {
            return match old.xRealloc {
                Some(realloc) => realloc(ptr, new_size),
                None => std::ptr::null_mut(),
            };
        }
        let fresh = hook_malloc(new_size);
        if fresh.is_null() {
            return std::ptr::null_mut();
        }
        std::ptr::copy_nonoverlapping(ptr as *const u8, fresh as *mut u8, old_size.min(new_len));
        hook_free(ptr);
        fresh
    }

    unsafe fn install() -> bool {
        let mut old: ffi::sqlite3_mem_methods = std::mem::zeroed();
        let rc = ffi::sqlite3_config(
            ffi::SQLITE_CONFIG_GETMALLOC,
            &mut old as *mut ffi::sqlite3_mem_methods,
        );
        if rc != ffi::SQLITE_OK {
            crate::error_log!(
                "CopyAttach: sqlite3_config(SQLITE_CONFIG_GETMALLOC) failed rc={rc}; SQLite large buffers keep the default allocator"
            );
            return false;
        }
        if OLD_METHODS.set(MethodsHolder(old)).is_err() {
            crate::error_log!("CopyAttach: SQLite allocator defaults were already captured");
            return false;
        }
        let replacement = ffi::sqlite3_mem_methods {
            xMalloc: Some(hook_malloc),
            xFree: Some(hook_free),
            xRealloc: Some(hook_realloc),
            xSize: old.xSize,
            xRoundup: old.xRoundup,
            xInit: old.xInit,
            xShutdown: old.xShutdown,
            pAppData: old.pAppData,
        };
        let rc = ffi::sqlite3_config(
            ffi::SQLITE_CONFIG_MALLOC,
            &replacement as *const ffi::sqlite3_mem_methods,
        );
        if rc != ffi::SQLITE_OK {
            crate::error_log!("CopyAttach: sqlite3_config(SQLITE_CONFIG_MALLOC) failed rc={rc}; SQLite allocator hook not installed");
            return false;
        }
        true
    }

    pub(crate) fn ensure_installed() -> bool {
        *HOOK_RESULT.get_or_init(|| unsafe { install() })
    }
}

pub(crate) fn ensure_sqlite_allocator_hook() -> bool {
    sqlite_allocator::ensure_installed()
}
