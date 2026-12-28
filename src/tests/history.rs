use crate::history::{add_to_history, publish_persisted_entry, remove_deleted_entry};
use crate::types::ClipboardEntry;
use std::collections::HashSet;
use super::{make_image, make_test_image_rgba, make_text};

#[test]
fn test_add_text_item() {
    let history = vec![];
    let item = make_text("hello world", 100);
    let result = add_to_history(history, item);
    assert_eq!(result.len(), 1);
    assert_eq!(result[0].label(), "hello world");
}

#[test]
fn test_text_deduplication() {
    let history = vec![make_text("duplicate", 100)];
    let item = make_text("duplicate", 200);
    let result = add_to_history(history, item);
    assert_eq!(result.len(), 1);
    if let ClipboardEntry::Text { timestamp, .. } = &result[0] {
        assert_eq!(*timestamp, 200);
    }
}

#[test]
fn test_text_and_image_mixed() {
    let history = vec![];
    let t1 = make_text("text1", 100);
    let img_data = make_test_image_rgba(10, 10, 128);
    let i1 = make_image(&img_data, 10, 10, 200);
    let history = add_to_history(history, t1);
    let history = add_to_history(history, i1);
    assert_eq!(history.len(), 2);
    assert!(matches!(history[0], ClipboardEntry::Image { .. }));
    assert!(matches!(history[1], ClipboardEntry::Text { .. }));
}

#[test]
fn test_image_deduplication() {
    let img_data = make_test_image_rgba(8, 8, 200);
    let img1 = make_image(&img_data, 8, 8, 100);
    let img2 = make_image(&img_data, 8, 8, 200);
    let history = vec![img1];
    let result = add_to_history(history, img2);
    assert_eq!(result.len(), 1);
    if let ClipboardEntry::Image { timestamp, .. } = &result[0] {
        assert_eq!(*timestamp, 200);
    }
}

#[test]
fn test_add_multiple_items_order() {
    let history = vec![];
    let items = ["c", "b", "a"];
    let mut history = history;
    for (i, &s) in items.iter().enumerate() {
        history = add_to_history(history, make_text(s, i as u64));
    }
    assert_eq!(history.len(), 3);
    assert_eq!(history[0].label(), "a");
}

#[test]
fn test_in_memory_order_newest_first() {
    let mut hist = Vec::new();
    for i in 0..5 {
        hist = add_to_history(hist, make_text(&format!("item-{}", i), i as u64));
    }
    assert_eq!(hist.len(), 5);
    assert_eq!(hist[0].label(), "item-4");
    assert_eq!(hist[4].label(), "item-0");
}

#[test]
fn test_text_hash_is_stable_fnv1a() {
    assert_eq!(crate::types::text_hash(""), 0xcbf2_9ce4_8422_2325);
    assert_eq!(crate::types::text_hash("a"), 0xaf63_dc4c_8601_ec8c);
    assert_eq!(crate::types::text_hash("foobar"), 0x8594_4171_f739_67e8);
}

#[test]
fn test_add_to_history_preserves_custom_label_on_recapture() {
    let mut hist = Vec::new();
    let mut entry1 = make_text("api-key-secret-12345", 100);
    let original_id = entry1.entry_id();
    if let ClipboardEntry::Text { ref mut custom_label, .. } = entry1 {
        *custom_label = "Production API Key".to_string();
    }
    hist = add_to_history(hist, entry1);
    assert_eq!(hist[0].custom_label(), "Production API Key");
    assert_eq!(hist[0].entry_id(), original_id);

    let entry2 = make_text("api-key-secret-12345", 200);
    let new_id = entry2.entry_id();
    assert_ne!(original_id, new_id);

    hist = add_to_history(hist, entry2);
    assert_eq!(hist.len(), 1, "deduplicated to 1 entry");
    assert_eq!(hist[0].entry_id(), original_id, "preserved original stable ID");
    assert_eq!(hist[0].custom_label(), "Production API Key", "preserved custom label across re-capture");
}

#[test]
fn test_publish_persisted_entry_uses_row_id_and_sorted_position() {
    let mut hist = vec![make_text("newer", 300), make_text("older", 100)];
    let middle = make_text("middle", 200);
    let expected_id = middle.entry_id();
    publish_persisted_entry(&mut hist, middle, 42, &HashSet::new());
    assert_eq!(hist.len(), 3);
    assert_eq!(hist[0].label(), "newer");
    let ClipboardEntry::Text { id, db_id, .. } = &hist[1] else { panic!("expected text entry") };
    assert_eq!(*id, expected_id);
    assert_eq!(*db_id, 42, "db_id must come from the INSERT row id, not the head position");
    assert_eq!(hist[2].label(), "older");
}

#[test]
fn test_publish_persisted_entry_removes_stale_rows_and_orders_same_second_by_row_id() {
    let mut stale = make_text("stale", 200);
    if let ClipboardEntry::Text { db_id, .. } = &mut stale {
        *db_id = 7;
    }
    let mut kept = make_text("kept", 200);
    if let ClipboardEntry::Text { db_id, .. } = &mut kept {
        *db_id = 9;
    }
    let mut hist = vec![kept, stale];
    let mut removed = HashSet::new();
    removed.insert(7);
    publish_persisted_entry(&mut hist, make_text("fresh", 200), 12, &removed);
    let rows: Vec<(String, i64)> = hist.iter().map(|entry| (entry.label().to_string(), entry.db_id())).collect();
    assert_eq!(rows, vec![("fresh".to_string(), 12), ("kept".to_string(), 9)]);
}

#[test]
fn test_publish_persisted_entry_with_own_row_id_moves_item_to_top() {
    let mut older = make_text("older", 100);
    if let ClipboardEntry::Text { db_id, .. } = &mut older { *db_id = 5; }
    let mut pasted = make_text("pasted", 201);
    if let ClipboardEntry::Text { db_id, .. } = &mut pasted { *db_id = 12; }
    let expected_id = pasted.entry_id();
    let mut hist = vec![older, pasted.clone()];
    let mut removed = HashSet::new();
    removed.insert(12);
    publish_persisted_entry(&mut hist, pasted, 12, &removed);
    let rows: Vec<(String, i64, u64)> = hist
        .iter()
        .map(|e| (e.label().to_string(), e.db_id(), e.timestamp()))
        .collect();
    assert_eq!(rows, vec![("pasted".to_string(), 12, 201), ("older".to_string(), 5, 100)]);
    assert_eq!(hist[0].entry_id(), expected_id, "entry_id stays stable through a same-row move");
}

#[test]
fn test_remove_deleted_entry_keeps_concurrent_recapture() {
    let mut hist = Vec::new();
    let mut deleted = make_text("delete-me", 100);
    if let ClipboardEntry::Text { db_id, .. } = &mut deleted {
        *db_id = 7;
    }
    let deleted_id = deleted.entry_id();
    hist = add_to_history(hist, deleted);

    let mut recaptured = make_text("delete-me", 200);
    if let ClipboardEntry::Text { id, db_id, .. } = &mut recaptured {
        *id = deleted_id;
        *db_id = 42;
    }
    hist = add_to_history(hist, recaptured);
    assert_eq!(hist.len(), 1);

    remove_deleted_entry(&mut hist, 7);

    assert_eq!(hist.len(), 1, "the fresh capture must survive the delete");
    assert_eq!(hist[0].db_id(), 42);
}

#[test]
fn test_remove_deleted_entry_removes_the_deleted_row() {
    let mut hist = Vec::new();
    let mut entry = make_text("delete-me", 100);
    if let ClipboardEntry::Text { db_id, .. } = &mut entry {
        *db_id = 7;
    }
    hist = add_to_history(hist, entry);

    remove_deleted_entry(&mut hist, 7);

    assert!(hist.is_empty(), "the entry pointing at the deleted row goes");
}

#[test]
fn test_remove_deleted_entry_no_match_is_noop() {
    let mut hist = Vec::new();
    let mut entry = make_text("keep-me", 100);
    if let ClipboardEntry::Text { db_id, .. } = &mut entry {
        *db_id = 7;
    }
    hist = add_to_history(hist, entry);
    remove_deleted_entry(&mut hist, 999);

    assert_eq!(hist.len(), 1);
    assert_eq!(hist[0].db_id(), 7);
}

#[test]
fn test_text_capture_predicate_allows_single_char_and_rejects_pure_whitespace() {
    let rules = crate::ignore::IgnoreRules::default();

    let should_capture = |text: &str| -> bool {
        let trimmed = text.trim();
        !trimmed.is_empty() && !rules.ignores_text(text)
    };

    assert!(should_capture("a"), "single ASCII char must be captured by default");
    assert!(should_capture("1"), "single digit must be captured by default");
    assert!(should_capture("中"), "single CJK char must be captured by default");
    assert!(should_capture(" a "), "padded single char must be captured");

    assert!(!should_capture(""), "empty text must not be captured");
    assert!(!should_capture("   "), "whitespace-only text must not be captured");
    assert!(!should_capture("\n\t  \r\n"), "mixed whitespace must not be captured");
}
