use std::collections::BTreeSet;
use std::ffi::{c_char, c_int, CStr};
use std::sync::atomic::Ordering;

use crate::backend::{mark_history_changed, try_backend};
use crate::db::tags::{self, EditError};
use crate::types::{bounded_preview, label_from_text, text_hash, ClipboardEntry};

const EDIT_OK: c_int = 1;
const CREATE_REUSED: c_int = 2;

fn edit_code(error: EditError) -> c_int {
    match error {
        EditError::Database => 0,
        EditError::BlankText => -1,
        EditError::NotEditable => -2,
        EditError::Conflict => -3,
        EditError::EmbeddedNul => -4,
        EditError::InvalidMetadata => -5,
    }
}

fn borrow_str<'a>(ptr: *const c_char) -> Result<Option<&'a str>, EditError> {
    if ptr.is_null() {
        return Ok(None);
    }
    unsafe { CStr::from_ptr(ptr) }.to_str().map(Some).map_err(|e| {
        crate::error_log!("CopyAttach: text edit rejected: invalid UTF-8: {e}");
        EditError::Database
    })
}

fn lock<'a, T>(mutex: &'a std::sync::Mutex<T>, name: &str) -> Result<std::sync::MutexGuard<'a, T>, EditError> {
    mutex.lock().map_err(|e| {
        crate::error_log!("CopyAttach: {name} mutex poisoned in text edit: {e}");
        EditError::Database
    })
}

fn commit_edit<T>(
    write: impl FnOnce(&rusqlite::Connection, usize) -> Result<T, EditError>,
    publish: impl FnOnce(&mut Vec<ClipboardEntry>, T),
) -> Result<(), EditError> {
    let b = try_backend().ok_or(EditError::Database)?;
    let conn = lock(&b.db, "DB")?;
    let mut hist = lock(&b.history, "history")?;
    let tx = conn.unchecked_transaction().map_err(|e| {
        crate::error_log!("CopyAttach: failed to begin text edit: {e}");
        EditError::Database
    })?;
    let result = write(&tx, b.cleanup_threshold.load(Ordering::Relaxed))?;
    let favorites_after = crate::db::load_favorites(&tx).map_err(|()| EditError::Database)?;
    let tags_after = tags::load_tags(&tx).map_err(|()| EditError::Database)?;
    let mut favorites = lock(&b.favorites, "favorites")?;
    let mut tag_map = lock(&b.tags, "tags")?;
    tx.commit().map_err(|e| {
        crate::error_log!("CopyAttach: failed to commit text edit: {e}");
        EditError::Database
    })?;
    *favorites = favorites_after;
    *tag_map = tags_after;
    publish(&mut hist, result);
    mark_history_changed();
    Ok(())
}

fn parse_metadata<'a>(
    remark: *const c_char,
    raw_tags: *const c_char,
) -> Result<(Option<&'a str>, Option<BTreeSet<String>>), EditError> {
    let remark = borrow_str(remark)?.map(str::trim);
    if let Some(remark) = remark {
        tags::validate_custom_label(remark)?;
    }
    let tags = borrow_str(raw_tags)?.map(tags::parse_tags).transpose()?;
    Ok((remark, tags))
}

#[no_mangle]
pub extern "C" fn clipboard_set_entry_tags(entry_id: u64, tags: *const c_char) -> c_int {
    let run = || {
        let parsed = tags::parse_tags(borrow_str(tags)?.ok_or(EditError::InvalidMetadata)?)?;
        commit_edit(|conn, _| tags::set_entry_tags(conn, entry_id, &parsed), |_, ()| {})
    };
    run().map_or_else(edit_code, |()| EDIT_OK)
}

#[no_mangle]
pub extern "C" fn clipboard_create_favorite_text(
    text: *const c_char,
    custom_label: *const c_char,
    tags: *const c_char,
    out_entry_id: *mut u64,
) -> c_int {
    let run = || {
        let text = borrow_str(text)?.ok_or(EditError::BlankText)?;
        tags::validate_text(text)?;
        let (remark, parsed) = parse_metadata(custom_label, tags)?;
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|e| {
                crate::error_log!("CopyAttach: system clock precedes the epoch: {e}");
                EditError::Database
            })?
            .as_secs();
        let mut outcome = (0, false);
        commit_edit(
            |conn, threshold| {
                tags::create_favorite_text(
                    conn, text, remark.unwrap_or(""), &parsed.unwrap_or_default(), now, threshold,
                )
            },
            |hist, created| {
                outcome = (created.entry.entry_id(), created.reused);
                crate::history::publish_persisted_entry(hist, created.entry, created.row_id, &created.removed);
            },
        )?;
        Ok(outcome)
    };
    match run() {
        Ok((entry_id, reused)) => {
            if !out_entry_id.is_null() {
                unsafe { *out_entry_id = entry_id };
            }
            if reused { CREATE_REUSED } else { EDIT_OK }
        }
        Err(e) => edit_code(e),
    }
}

#[no_mangle]
pub extern "C" fn clipboard_update_text_by_id(
    entry_id: u64,
    text: *const c_char,
    custom_label: *const c_char,
    tags: *const c_char,
) -> c_int {
    let run = || {
        let text = borrow_str(text)?.ok_or(EditError::BlankText)?;
        tags::validate_text(text)?;
        let (remark, parsed) = parse_metadata(custom_label, tags)?;
        commit_edit(
            |conn, _| tags::update_text(conn, entry_id, text, remark, parsed.as_ref()),
            |hist, ()| {
                let entry = hist.iter_mut().find(|e| e.entry_id() == entry_id);
                if let Some(ClipboardEntry::Text { preview, label, text_hash: hash, custom_label, .. }) = entry {
                    *preview = bounded_preview(text);
                    *label = label_from_text(text);
                    *hash = text_hash(text);
                    if let Some(remark) = remark {
                        *custom_label = remark.to_owned();
                    }
                } else {
                    crate::error_log!("CopyAttach: edited entry {entry_id} is not in the in-memory history");
                }
            },
        )
    };
    run().map_or_else(edit_code, |()| EDIT_OK)
}
