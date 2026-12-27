use std::collections::BTreeSet;
use std::ffi::CString;

use rusqlite::{params, Connection};

use super::backend::ensure_test_backend;
use super::{shared_state_guard, test_db};
use crate::backend::try_backend;
use crate::db::backup::{export_backup, restore_backup_merge, restore_backup_overwrite};
use crate::db::tags::{create_favorite_text, load_tags, parse_tags, set_entry_tags, update_text, EditError};
use crate::db::{
    ensure_history_table, load_favorites, load_history_from_db, load_quick_slots, search_history,
    set_favorite, soft_delete_row, toggle_quick_slot, trim_db_history, FTS_MAX_INDEXED_TEXT_LEN,
};
use crate::ffi::{
    clipboard_clear_history, clipboard_create_favorite_text, clipboard_delete_by_id,
    clipboard_set_entry_tags, clipboard_undo_delete, clipboard_update_text_by_id,
};
use crate::types::text_hash;

fn tags(raw: &str) -> BTreeSet<String> {
    parse_tags(raw).unwrap()
}

fn create(conn: &Connection, text: &str, remark: &str, raw_tags: &str, now: u64) -> u64 {
    create_favorite_text(conn, text, remark, &tags(raw_tags), now, 500).unwrap().entry.entry_id()
}

fn count(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |r| r.get(0)).unwrap()
}

fn temp_path(name: &str) -> std::path::PathBuf {
    let path = std::env::temp_dir().join(format!("copyattach-tags-{name}-{}.cabackup", std::process::id()));
    let _ = std::fs::remove_file(&path);
    path
}

fn ffi_create(text: &str, remark: &str, raw_tags: &str) -> (i32, u64) {
    let (text, remark, raw_tags) =
        (CString::new(text).unwrap(), CString::new(remark).unwrap(), CString::new(raw_tags).unwrap());
    let mut id = 0u64;
    let code = clipboard_create_favorite_text(text.as_ptr(), remark.as_ptr(), raw_tags.as_ptr(), &mut id);
    (code, id)
}

#[test]
fn test_tags_are_trimmed_deduplicated_and_bounded() {
    assert_eq!(tags(" 工作 \n\n工作\n模板"), BTreeSet::from(["工作".to_string(), "模板".to_string()]));
    assert!(tags(" \n ").is_empty());
    assert!(parse_tags(&"标".repeat(24)).is_ok());
    assert_eq!(parse_tags(&"标".repeat(25)), Err(EditError::InvalidMetadata));
    assert_eq!(parse_tags("a\tb"), Err(EditError::InvalidMetadata));
    assert!(crate::db::tags::validate_custom_label(&"备".repeat(200)).is_ok());
    assert_eq!(crate::db::tags::validate_custom_label(&"备".repeat(201)), Err(EditError::InvalidMetadata));
    assert_eq!(crate::db::tags::validate_custom_label("第一行\n第二行"), Err(EditError::InvalidMetadata));
    assert_eq!(crate::db::tags::validate_custom_label("a\tb"), Err(EditError::InvalidMetadata));
}

#[test]
fn test_tag_crud_search_and_favorite_policy() {
    let conn = test_db();
    let id = create(&conn, "正文", "", "", 1);
    set_favorite(&conn, id, false).unwrap();
    set_entry_tags(&conn, id, &tags("发票\n100%")).unwrap();
    assert_eq!(load_tags(&conn).unwrap()[&id], ["100%", "发票"]);
    assert!(load_favorites(&conn).unwrap().contains(&id), "a new tag must favorite the entry");
    assert_eq!(search_history(&conn, "发票"), [id]);
    assert_eq!(search_history(&conn, "#发票"), [id]);
    assert_eq!(search_history(&conn, "＃发票"), [id]);
    assert!(search_history(&conn, "#").is_empty());
    assert_eq!(search_history(&conn, "0%"), [id]);
    assert!(search_history(&conn, "0_").is_empty(), "LIKE wildcards must stay literal");

    set_favorite(&conn, id, false).unwrap();
    set_entry_tags(&conn, id, &tags("发票")).unwrap();
    assert!(!load_favorites(&conn).unwrap().contains(&id), "removing a tag must not favorite again");
    set_entry_tags(&conn, id, &tags("")).unwrap();
    assert!(load_tags(&conn).unwrap().is_empty());
    assert_eq!(set_entry_tags(&conn, 999_999, &tags("x")), Err(EditError::NotEditable));
}

#[test]
fn test_mirror_refresh_tracks_trim_and_duplicate_migration() {
    let conn = test_db();
    let tagged = create(&conn, "same", "", "旧", 1);
    set_favorite(&conn, tagged, false).unwrap();
    let dropped = create(&conn, "gone", "", "去", 2);
    set_favorite(&conn, dropped, false).unwrap();
    let mirror = std::sync::Mutex::new(load_tags(&conn).unwrap());
    assert_eq!(mirror.lock().unwrap()[&tagged], ["旧"]);
    let removed = trim_db_history(&conn, 1).unwrap();
    assert!(!removed.is_empty());
    crate::db::tags::refresh_mirror(&conn, &mirror).unwrap();
    assert_eq!(*mirror.lock().unwrap(), load_tags(&conn).unwrap());
    assert!(!mirror.lock().unwrap().contains_key(&tagged));
    assert_eq!(mirror.lock().unwrap()[&dropped], ["去"]);

    let dup_conn = test_db();
    let old = create(&dup_conn, "same", "", "旧", 1);
    set_favorite(&dup_conn, old, false).unwrap();
    let dup_mirror = std::sync::Mutex::new(load_tags(&dup_conn).unwrap());
    let newer = old + 1000;
    let entry = crate::types::ClipboardEntry::text_entry(newer, "same", 3, String::new(), String::new(), 0);
    crate::db::insert_entry_to_db(&dup_conn, &entry, Some("same"), None, None).unwrap();
    let duplicates = crate::db::delete_matching_entry(&dup_conn, &entry, Some("same")).unwrap();
    assert!(!duplicates.is_empty());
    crate::db::tags::refresh_mirror(&dup_conn, &dup_mirror).unwrap();
    assert_eq!(dup_mirror.lock().unwrap()[&newer], ["旧"]);
    assert!(!dup_mirror.lock().unwrap().contains_key(&old));
}

#[test]
fn test_old_schema_gains_tag_storage() {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch(
        "CREATE TABLE clipboard_deleted (row_id INTEGER PRIMARY KEY, entry_id INTEGER NOT NULL,
             deleted_at INTEGER NOT NULL, was_favorite INTEGER NOT NULL DEFAULT 0);",
    )
    .unwrap();
    ensure_history_table(&conn).unwrap();
    ensure_history_table(&conn).unwrap();
    conn.prepare("SELECT was_tags FROM clipboard_deleted").unwrap();
    assert!(load_tags(&conn).unwrap().is_empty());
}

#[test]
fn test_trim_removes_tags_of_unfavorited_entries_only() {
    let conn = test_db();
    let dropped = create(&conn, "old", "", "旧", 1);
    let kept = create(&conn, "kept", "", "留", 2);
    set_favorite(&conn, dropped, false).unwrap();
    trim_db_history(&conn, 1).unwrap();
    let left = load_tags(&conn).unwrap();
    assert!(!left.contains_key(&dropped));
    assert_eq!(left[&kept], ["留"]);
}

#[test]
fn test_create_duplicate_reuses_live_entry_and_merges_metadata() {
    let conn = test_db();
    let first = create(&conn, "same", "旧备注", "甲", 1);
    create(&conn, "newer", "", "", 2);
    let again = create_favorite_text(&conn, "same", "", &tags("乙"), 3, 500).unwrap();
    assert!(again.reused);
    assert_eq!(again.entry.entry_id(), first);
    assert_eq!(again.entry.custom_label(), "旧备注");
    assert_eq!(count(&conn, "SELECT COUNT(*) FROM clipboard_history WHERE text = 'same'"), 1);
    assert_eq!(load_history_from_db(&conn, 500)[0].entry_id(), first, "a reused entry moves to the top");
    assert_eq!(load_tags(&conn).unwrap()[&first], ["乙", "甲"]);
    assert!(load_favorites(&conn).unwrap().contains(&first));
}

#[test]
fn test_update_text_keeps_identity_and_resyncs_search() {
    let conn = test_db();
    let id = create(&conn, "original searchable body", "备注", "甲", 7);
    toggle_quick_slot(&conn, id, 3).unwrap();
    update_text(&conn, id, "\n替换后的全新正文 replaced", None, None).unwrap();

    assert!(search_history(&conn, "original").is_empty());
    assert!(search_history(&conn, "or").is_empty());
    assert_eq!(search_history(&conn, "replaced"), [id]);
    assert_eq!(search_history(&conn, "全新正文"), [id]);
    let row: (i64, String, String, String, i64) = conn
        .query_row("SELECT hash, preview, label, custom_label, timestamp FROM clipboard_history", [], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))
        })
        .unwrap();
    let text = "\n替换后的全新正文 replaced";
    assert_eq!(row, (text_hash(text) as i64, text.into(), "替换后的全新正文 replaced".into(), "备注".into(), 7));
    assert!(load_favorites(&conn).unwrap().contains(&id));
    assert_eq!(load_quick_slots(&conn).unwrap()[2], id);
    assert_eq!(load_tags(&conn).unwrap()[&id], ["甲"]);
}

#[test]
fn test_update_text_crosses_the_fts_cap_in_both_directions() {
    let conn = test_db();
    let id = create(&conn, "short needle", "", "", 1);
    let long = format!("{} hugeneedle", "x".repeat(FTS_MAX_INDEXED_TEXT_LEN as usize));
    update_text(&conn, id, &long, None, None).unwrap();
    assert_eq!(count(&conn, "SELECT COUNT(*) FROM clipboard_fts"), 0);
    assert_eq!(search_history(&conn, "hugeneedle"), [id]);
    assert!(search_history(&conn, "short needle").is_empty());
    update_text(&conn, id, "small again", None, None).unwrap();
    assert_eq!(count(&conn, "SELECT COUNT(*) FROM clipboard_fts"), 1);
    assert_eq!(search_history(&conn, "small again"), [id]);
    assert!(search_history(&conn, "hugeneedle").is_empty());
}

#[test]
fn test_update_text_rejects_conflicts_nul_and_non_text() {
    let conn = test_db();
    let first = create(&conn, "first", "", "", 1);
    create(&conn, "second", "", "", 2);
    assert_eq!(update_text(&conn, first, "second", Some("x"), None), Err(EditError::Conflict));
    assert_eq!(search_history(&conn, "first"), [first], "a rejected edit must leave the entry unchanged");
    assert_eq!(update_text(&conn, first, "first", Some("只改备注"), None), Ok(()));
    let nul = create(&conn, "a\0b", "", "", 3);
    assert_eq!(update_text(&conn, nul, "a", None, None), Err(EditError::EmbeddedNul));
    assert_eq!(update_text(&conn, 999_999, "x", None, None), Err(EditError::NotEditable));
    conn.execute(
        "INSERT INTO clipboard_history (entry_id, entry_type, timestamp, hash) VALUES (888888, 1, 1, 1)",
        [],
    )
    .unwrap();
    assert_eq!(update_text(&conn, 888_888, "x", None, None), Err(EditError::NotEditable));
    let row: i64 = conn
        .query_row("SELECT id FROM clipboard_history WHERE entry_id = ?1", params![first as i64], |r| r.get(0))
        .unwrap();
    soft_delete_row(&conn, row).unwrap();
    assert_eq!(update_text(&conn, first, "x", None, None), Err(EditError::NotEditable));
}

#[test]
fn test_backup_restores_tags_in_both_modes() {
    let source = test_db();
    let shared = create(&source, "shared", "", "备份", 1);
    let deleted = create(&source, "deleted", "", "已删", 2);
    let unique = create(&source, "unique", "", "独有", 3);
    let row: i64 = source
        .query_row("SELECT id FROM clipboard_history WHERE entry_id = ?1", params![deleted as i64], |r| r.get(0))
        .unwrap();
    soft_delete_row(&source, row).unwrap();
    source.execute("INSERT INTO clipboard_entry_tags VALUES (777777, '孤立')", []).unwrap();
    let path = temp_path("modes");
    export_backup(&source, &path).unwrap();
    assert_eq!(count(&Connection::open(&path).unwrap(), "SELECT COUNT(*) FROM clipboard_entry_tags"), 2);

    let mut target = test_db();
    let local = create(&target, "shared", "", "本地", 5);
    let (_, _, snapshot) = restore_backup_merge(&mut target, &path, 500).unwrap();
    assert_eq!(snapshot.tags[&local], ["备份", "本地"]);
    assert_eq!(snapshot.tags.len(), 2);
    assert_eq!(snapshot.tags, load_tags(&target).unwrap());

    let (_, _, snapshot) = restore_backup_overwrite(&mut target, &path, 500).unwrap();
    assert_eq!(snapshot.tags[&shared], ["备份"]);
    assert_eq!(snapshot.tags[&unique], ["独有"]);
    assert_eq!(snapshot.tags, load_tags(&target).unwrap());
    std::fs::remove_file(path).unwrap();
}

#[test]
fn test_backup_without_tag_table_still_restores() {
    let source = test_db();
    create(&source, "legacy", "", "x", 1);
    let path = temp_path("legacy");
    export_backup(&source, &path).unwrap();
    Connection::open(&path)
        .unwrap()
        .execute_batch("DROP TRIGGER clipboard_entry_tags_ad; DROP TABLE clipboard_entry_tags;")
        .unwrap();
    let mut target = test_db();
    let local = create(&target, "local", "", "本地", 2);
    let (added, _, snapshot) = restore_backup_merge(&mut target, &path, 500).unwrap();
    assert_eq!(added, 1);
    assert_eq!(snapshot.tags[&local], ["本地"]);
    let (_, _, snapshot) = restore_backup_overwrite(&mut target, &path, 500).unwrap();
    assert_eq!(snapshot.items.len(), 1);
    assert!(snapshot.tags.is_empty());
    std::fs::remove_file(path).unwrap();
}

#[test]
fn test_ffi_create_edit_delete_undo_and_clear_keep_mirrors_in_sync() {
    let _shared = shared_state_guard();
    ensure_test_backend();
    let b = try_backend().unwrap();
    assert_eq!(clipboard_clear_history(), 1);
    let revision = crate::backend::HISTORY_REVISION.load(std::sync::atomic::Ordering::Relaxed);

    assert_eq!(ffi_create(" \n", "", "").0, -1);
    assert_eq!(ffi_create("x", "", &"t".repeat(25)).0, -5);
    assert_eq!(ffi_create("x", &"r".repeat(201), "").0, -5);
    let (code, id) = ffi_create("ffi body", "备注", "甲\n乙");
    assert_eq!(code, 1);
    assert_eq!(ffi_create("ffi body", "", "丙"), (2, id));
    let (_, other) = ffi_create("other body", "", "");
    assert!(crate::backend::HISTORY_REVISION.load(std::sync::atomic::Ordering::Relaxed) > revision);
    assert_eq!(b.history.lock().unwrap().len(), 2);
    assert_eq!(b.tags.lock().unwrap()[&id], ["丙", "乙", "甲"]);
    assert!(b.favorites.lock().unwrap().contains(&id));

    let duplicate = CString::new("other body").unwrap();
    let edited = CString::new("edited body").unwrap();
    let kept_tag = CString::new("甲").unwrap();
    let null = std::ptr::null();
    assert_eq!(clipboard_update_text_by_id(id, duplicate.as_ptr(), null, null), -3);
    assert_eq!(clipboard_update_text_by_id(id, edited.as_ptr(), null, null), 1);
    {
        let hist = b.history.lock().unwrap();
        let entry = hist.iter().find(|e| e.entry_id() == id).unwrap();
        assert_eq!((entry.preview().as_str(), entry.custom_label()), ("edited body", "备注"));
        assert_eq!(entry.content_hash(), text_hash("edited body"));
    }
    assert_eq!(clipboard_set_entry_tags(id, kept_tag.as_ptr()), 1);
    assert_eq!(clipboard_set_entry_tags(id, null), -5);

    assert_eq!(clipboard_delete_by_id(id), 1);
    assert!(!b.tags.lock().unwrap().contains_key(&id));
    assert!(load_tags(&b.db.lock().unwrap()).unwrap().is_empty());
    assert_eq!(clipboard_undo_delete(), 1);
    assert_eq!(b.tags.lock().unwrap()[&id], ["甲"]);
    assert_eq!(*b.tags.lock().unwrap(), load_tags(&b.db.lock().unwrap()).unwrap());
    assert!(b.favorites.lock().unwrap().contains(&id));

    assert_eq!(clipboard_delete_by_id(other), 1);
    assert_eq!(clipboard_clear_history(), 1);
    assert!(b.tags.lock().unwrap().is_empty());
    assert_eq!(count(&b.db.lock().unwrap(), "SELECT COUNT(*) FROM clipboard_entry_tags"), 0);
}
