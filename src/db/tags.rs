use std::collections::{BTreeSet, HashMap, HashSet};

use rusqlite::{params, Connection};

use crate::db::crud::{delete_matching_entry, insert_entry_to_db, trim_db_history_keeping};
use crate::types::{bounded_preview, label_from_text, text_hash, ClipboardEntry, MAX_CUSTOM_LABEL_SCALARS};

pub(crate) const MAX_TAG_SCALARS: usize = 24;

pub(crate) type TagMap = HashMap<u64, Vec<String>>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum EditError {
    Database,
    BlankText,
    NotEditable,
    Conflict,
    EmbeddedNul,
    InvalidMetadata,
}

fn db_error(context: &str) -> impl Fn(rusqlite::Error) -> EditError + '_ {
    move |e| {
        crate::error_log!("CopyAttach: {context}: {e}");
        EditError::Database
    }
}

pub(crate) fn parse_tags(raw: &str) -> Result<BTreeSet<String>, EditError> {
    let mut tags = BTreeSet::new();
    for tag in raw.split('\n').map(str::trim).filter(|tag| !tag.is_empty()) {
        if tag.chars().count() > MAX_TAG_SCALARS || tag.chars().any(char::is_control) {
            crate::error_log!("CopyAttach: tag rejected: over {MAX_TAG_SCALARS} scalars or contains control characters");
            return Err(EditError::InvalidMetadata);
        }
        tags.insert(tag.to_owned());
    }
    Ok(tags)
}

pub(crate) fn validate_text(text: &str) -> Result<(), EditError> {
    if text.trim().is_empty() {
        return Err(EditError::BlankText);
    }
    Ok(())
}

pub(crate) fn validate_custom_label(label: &str) -> Result<(), EditError> {
    if label.chars().count() > MAX_CUSTOM_LABEL_SCALARS || label.chars().any(char::is_control) {
        crate::error_log!("CopyAttach: remark rejected: over {MAX_CUSTOM_LABEL_SCALARS} scalars or contains control characters");
        return Err(EditError::InvalidMetadata);
    }
    Ok(())
}

pub(crate) fn load_tags(conn: &Connection) -> Result<TagMap, ()> {
    let load = || -> Result<TagMap, rusqlite::Error> {
        let mut stmt = conn.prepare("SELECT entry_id, tag FROM clipboard_entry_tags ORDER BY entry_id, tag")?;
        let mut rows = stmt.query([])?;
        let mut tags = TagMap::new();
        while let Some(row) = rows.next()? {
            tags.entry(row.get::<_, i64>(0)? as u64).or_default().push(row.get(1)?);
        }
        Ok(tags)
    };
    load().map_err(|e| crate::error_log!("CopyAttach: failed to load tags: {e}"))
}

pub(crate) fn refresh_mirror(conn: &Connection, mirror: &std::sync::Mutex<TagMap>) -> Result<(), ()> {
    let fresh = load_tags(conn)?;
    let mut guard = mirror.lock().map_err(|e| {
        crate::error_log!("CopyAttach: tags mirror mutex poisoned while refreshing: {e}");
    })?;
    *guard = fresh;
    Ok(())
}

pub(crate) fn refresh_after_removal(conn: &Connection, any_removed: bool) {
    if !any_removed {
        return;
    }
    let Some(b) = crate::backend::try_backend() else { return };
    if refresh_mirror(conn, &b.tags).is_err() {
        crate::error_log!("CopyAttach: failed to refresh the tag mirror after history was trimmed or deduplicated");
    }
}

pub(crate) fn prune_orphan_tags(conn: &Connection) -> Result<usize, ()> {
    conn.execute(
        "DELETE FROM clipboard_entry_tags
         WHERE entry_id NOT IN (SELECT entry_id FROM clipboard_history
                                WHERE id NOT IN (SELECT row_id FROM clipboard_deleted))",
        [],
    )
    .map_err(|e| crate::error_log!("CopyAttach: failed to prune orphan tags: {e}"))
}

pub(crate) fn restore_deleted_tags(conn: &Connection, row_id: i64, entry_id: u64) -> Result<(), ()> {
    let restore = || -> Result<(), rusqlite::Error> {
        let saved: String = conn.query_row(
            "SELECT was_tags FROM clipboard_deleted WHERE row_id = ?1",
            params![row_id],
            |row| row.get(0),
        )?;
        for tag in saved.split('\n').filter(|tag| !tag.is_empty()) {
            conn.execute(
                "INSERT OR IGNORE INTO clipboard_entry_tags (entry_id, tag) VALUES (?1, ?2)",
                params![entry_id as i64, tag],
            )?;
        }
        Ok(())
    };
    restore().map_err(|e| crate::error_log!("CopyAttach: failed to restore tags of entry {entry_id}: {e}"))
}

fn add_favorite(conn: &Connection, entry_id: i64) -> Result<(), EditError> {
    conn.execute("INSERT OR IGNORE INTO clipboard_favorites (entry_id) VALUES (?1)", params![entry_id])
        .map(|_| ())
        .map_err(db_error("failed to favorite the edited entry"))
}

fn insert_tags(conn: &Connection, entry_id: i64, tags: &BTreeSet<String>) -> Result<usize, EditError> {
    let mut added = 0;
    for tag in tags {
        added += conn
            .execute(
                "INSERT OR IGNORE INTO clipboard_entry_tags (entry_id, tag) VALUES (?1, ?2)",
                params![entry_id, tag],
            )
            .map_err(db_error("failed to insert a tag"))?;
    }
    Ok(added)
}

fn replace_tags(conn: &Connection, entry_id: i64, tags: &BTreeSet<String>) -> Result<(), EditError> {
    let current: BTreeSet<String> = {
        let mut stmt = conn
            .prepare("SELECT tag FROM clipboard_entry_tags WHERE entry_id = ?1")
            .map_err(db_error("failed to prepare the tag read"))?;
        let rows = stmt
            .query_map(params![entry_id], |row| row.get(0))
            .map_err(db_error("failed to read tags"))?;
        rows.collect::<Result<_, _>>().map_err(db_error("failed to read a tag"))?
    };
    for tag in current.difference(tags) {
        conn.execute("DELETE FROM clipboard_entry_tags WHERE entry_id = ?1 AND tag = ?2", params![entry_id, tag])
            .map_err(db_error("failed to remove a tag"))?;
    }
    if insert_tags(conn, entry_id, tags)? > 0 {
        add_favorite(conn, entry_id)?;
    }
    Ok(())
}

pub(crate) fn set_entry_tags(conn: &Connection, entry_id: u64, tags: &BTreeSet<String>) -> Result<(), EditError> {
    let live: bool = conn
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM clipboard_history
                            WHERE entry_id = ?1 AND id NOT IN (SELECT row_id FROM clipboard_deleted))",
            params![entry_id as i64],
            |row| row.get(0),
        )
        .map_err(db_error("failed to look up the tagged entry"))?;
    if !live {
        crate::error_log!("CopyAttach: tag update for unknown entry {entry_id}");
        return Err(EditError::NotEditable);
    }
    replace_tags(conn, entry_id as i64, tags)
}

pub(crate) struct CreatedText {
    pub(crate) entry: ClipboardEntry,
    pub(crate) row_id: i64,
    pub(crate) removed: HashSet<i64>,
    pub(crate) reused: bool,
}

pub(crate) fn create_favorite_text(
    conn: &Connection,
    text: &str,
    remark: &str,
    tags: &BTreeSet<String>,
    now: u64,
    threshold: usize,
) -> Result<CreatedText, EditError> {
    let existing = conn
        .query_row(
            "SELECT entry_id, custom_label, source_name, source_bundle_id FROM clipboard_history
             WHERE id NOT IN (SELECT row_id FROM clipboard_deleted)
               AND entry_type = 0 AND hash = ?1 AND text = ?2
             ORDER BY id DESC LIMIT 1",
            params![text_hash(text) as i64, text],
            |row| Ok((row.get::<_, i64>(0)?, row.get::<_, String>(1)?, row.get(2)?, row.get(3)?)),
        )
        .map(Some)
        .or_else(|e| match e {
            rusqlite::Error::QueryReturnedNoRows => Ok(None),
            e => Err(e),
        })
        .map_err(db_error("failed to look up an existing favorite text"))?;
    let reused = existing.is_some();
    let (id, old_remark, source_name, source_bundle_id) = match existing {
        Some((id, remark, name, bundle)) => (id as u64, remark, name, bundle),
        None => (
            crate::backend::new_entry_id(),
            String::new(),
            "CopyAttach".to_string(),
            "cc.wonaren.copyattach".to_string(),
        ),
    };
    let mut entry = ClipboardEntry::text_entry(id, text, now, source_name, source_bundle_id, 0);
    if let ClipboardEntry::Text { custom_label, .. } = &mut entry {
        *custom_label = if remark.is_empty() { old_remark } else { remark.to_owned() };
    }
    let row_id = insert_entry_to_db(conn, &entry, Some(text), None, None).map_err(|()| EditError::Database)?;
    let duplicates = delete_matching_entry(conn, &entry, Some(text)).map_err(|()| EditError::Database)?;
    add_favorite(conn, id as i64)?;
    insert_tags(conn, id as i64, tags)?;
    let mut removed = trim_db_history_keeping(conn, threshold, Some(row_id)).map_err(|()| EditError::Database)?;
    removed.extend(duplicates);
    Ok(CreatedText { entry, row_id, removed, reused })
}

pub(crate) fn update_text(
    conn: &Connection,
    entry_id: u64,
    text: &str,
    remark: Option<&str>,
    tags: Option<&BTreeSet<String>>,
) -> Result<(), EditError> {
    let row = conn.query_row(
        "SELECT id, text FROM clipboard_history
         WHERE entry_id = ?1 AND entry_type = 0
           AND id NOT IN (SELECT row_id FROM clipboard_deleted)",
        params![entry_id as i64],
        |row| Ok((row.get::<_, i64>(0)?, row.get_ref(1)?.as_bytes()?.contains(&0))),
    );
    let (row_id, has_nul) = match row {
        Ok(row) => row,
        Err(rusqlite::Error::QueryReturnedNoRows) => {
            crate::error_log!("CopyAttach: text edit rejected: entry {entry_id} is missing or not text");
            return Err(EditError::NotEditable);
        }
        Err(e) => return Err(db_error("failed to read the edited entry")(e)),
    };
    if has_nul {
        crate::error_log!("CopyAttach: text edit rejected: entry {entry_id} contains NUL bytes");
        return Err(EditError::EmbeddedNul);
    }
    let hash = text_hash(text) as i64;
    let conflict: bool = conn
        .query_row(
            "SELECT EXISTS (SELECT 1 FROM clipboard_history
                            WHERE id NOT IN (SELECT row_id FROM clipboard_deleted)
                              AND entry_type = 0 AND hash = ?1 AND text = ?2 AND id != ?3)",
            params![hash, text, row_id],
            |row| row.get(0),
        )
        .map_err(db_error("failed to check for a duplicate of the edited text"))?;
    if conflict {
        crate::error_log!("CopyAttach: text edit rejected: entry {entry_id} would duplicate another entry");
        return Err(EditError::Conflict);
    }
    conn.execute(
        "UPDATE clipboard_history
         SET text = ?1, hash = ?2, preview = ?3, label = ?4, custom_label = COALESCE(?5, custom_label)
         WHERE id = ?6",
        params![text, hash, bounded_preview(text), label_from_text(text), remark, row_id],
    )
    .map_err(db_error("failed to update the edited text"))?;
    if let Some(tags) = tags {
        replace_tags(conn, entry_id as i64, tags)?;
    }
    Ok(())
}
