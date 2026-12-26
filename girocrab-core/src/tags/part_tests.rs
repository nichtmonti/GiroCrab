//! Tags per split part (#2773): a split booking carries its tags on its parts.

use rusqlite::{Connection, params};

use super::tests::{listed, merge, open, rule, seed, totals};
use crate::error::CoreError;
use crate::models::{Booking, BookingFilter, TransactionSplitInput};
use crate::test_support::TempDir;
use crate::vault::Vault;

fn part(uuid: Option<&str>, category_id: Option<i64>, amount_cents: i64) -> TransactionSplitInput {
    TransactionSplitInput {
        uuid: uuid.map(str::to_string),
        category_id,
        amount_cents,
        note: String::new(),
    }
}

/// Splits booking `id` into parts of `amounts` (new parts) and returns their uuids.
fn split(v: &Vault, id: i64, amounts: &[i64]) -> Vec<String> {
    let parts = amounts.iter().map(|a| part(None, None, *a)).collect();
    v.set_transaction_splits(id, parts).unwrap();
    v.list_transaction_splits(id)
        .unwrap()
        .into_iter()
        .map(|p| p.uuid)
        .collect()
}

fn booking(v: &Vault, filter: BookingFilter, id: i64) -> Option<Booking> {
    v.list_transactions(filter)
        .unwrap()
        .transactions
        .into_iter()
        .find(|b| b.id == id)
}

fn names(tags: &[super::BookingTag]) -> Vec<&str> {
    tags.iter().map(|t| t.name.as_str()).collect()
}

/// The tag names of each part of booking `id`, in part order.
fn part_names(v: &Vault, id: i64) -> Vec<Vec<String>> {
    booking(v, BookingFilter::default(), id)
        .unwrap()
        .parts
        .iter()
        .map(|p| names(&p.tags).iter().map(|n| n.to_string()).collect())
        .collect()
}

fn category(v: &Vault, name: &str) -> i64 {
    let c = v.db().unwrap();
    c.execute("INSERT INTO categories(name) VALUES (?1)", [name])
        .unwrap();
    c.last_insert_rowid()
}

#[test]
fn splitting_gives_every_part_the_tags_and_changes_no_sum() {
    let dir = TempDir::new("part-tags-split");
    let v = open(&dir, "a.db");
    // T1 -1 €, T2 -2 €, T3 -3 €
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    v.set_booking_tags(ids[2], vec![trip]).unwrap();
    let before = totals(&v, BookingFilter::default());

    split(&v, ids[2], &[-100, -200]);
    assert_eq!(part_names(&v, ids[2]), [["Urlaub"], ["Urlaub"]]);
    let b = booking(&v, BookingFilter::default(), ids[2]).unwrap();
    assert_eq!(names(&b.tags), ["Urlaub"], "the booking lists a tag once");
    assert_eq!(v.list_tags().unwrap()[0].booking_count, 1);
    assert_eq!(totals(&v, BookingFilter::default()), before);
}

#[test]
fn a_tag_on_one_part_counts_only_that_part() {
    let dir = TempDir::new("part-tags-one");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let food = category(&v, "Lebensmittel");
    let uuids = split(&v, ids[2], &[-100, -200]);
    v.set_part_tags(ids[2], uuids[0].clone(), vec![trip])
        .unwrap();
    assert_eq!(part_names(&v, ids[2]), vec![vec!["Urlaub"], vec![]]);

    // the tag counts the 1-€ part; the untagged row T1, T2 and the other part
    assert_eq!(
        totals(&v, BookingFilter::default()),
        vec![(Some(trip), 1, -100), (None, 3, -500)]
    );
    // the list keeps the booking under the tag and shows only that part's amount
    let by_tag = BookingFilter {
        tag_ids: vec![trip],
        ..Default::default()
    };
    assert_eq!(listed(&v, by_tag.clone()), [ids[2]]);
    assert_eq!(booking(&v, by_tag, ids[2]).unwrap().shown_cents, Some(-100));
    let untagged = BookingFilter {
        untagged_only: true,
        ..Default::default()
    };
    assert_eq!(listed(&v, untagged.clone()), ids);
    assert_eq!(
        booking(&v, untagged, ids[2]).unwrap().shown_cents,
        Some(-200)
    );

    // category and tag must meet on the same part
    let parts = |first: Option<i64>, second: Option<i64>| {
        vec![
            part(Some(&uuids[0]), first, -100),
            part(Some(&uuids[1]), second, -200),
        ]
    };
    let both = BookingFilter {
        tag_ids: vec![trip],
        category_id: Some(food),
        ..Default::default()
    };
    v.set_transaction_splits(ids[2], parts(None, Some(food)))
        .unwrap();
    assert!(listed(&v, both.clone()).is_empty());
    assert!(
        totals(
            &v,
            BookingFilter {
                category_id: Some(food),
                ..Default::default()
            }
        )
        .iter()
        .all(|t| t.0 != Some(trip))
    );
    let food_sum = |v: &Vault| {
        v.list_categories_filtered_amount(
            None,
            None,
            vec![],
            None,
            crate::models::BookingDirection::All,
            None,
            None,
            vec![trip],
            false,
        )
        .unwrap()
        .into_iter()
        .find(|c| c.id == food)
        .unwrap()
        .total_cents
    };
    assert_eq!(food_sum(&v), 0, "the food part carries no tag");
    v.set_transaction_splits(ids[2], parts(Some(food), None))
        .unwrap();
    assert_eq!(listed(&v, both), [ids[2]]);
    assert_eq!(food_sum(&v), -100);
}

#[test]
fn whole_booking_tag_edits_leave_a_split_booking_alone() {
    let dir = TempDir::new("part-tags-refuse");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    split(&v, ids[2], &[-100, -200]);

    assert!(matches!(
        v.set_booking_tags(ids[2], vec![trip]),
        Err(CoreError::InvalidInput { .. })
    ));
    // a selection leaves the split booking out and says so
    let added = v.add_tag_to_bookings(vec![ids[0], ids[2]], trip).unwrap();
    assert_eq!(
        (added.changed, added.skipped_split),
        (vec![ids[0]], vec![ids[2]])
    );
    let only_split = v.add_tag_to_bookings(vec![ids[2]], trip).unwrap();
    assert_eq!(
        (only_split.changed, only_split.skipped_split),
        (vec![], vec![ids[2]])
    );
    let removed = v
        .remove_tag_from_bookings(vec![ids[0], ids[2]], trip)
        .unwrap();
    assert_eq!(
        (removed.changed, removed.skipped_split),
        (vec![ids[0]], vec![ids[2]])
    );
    let removed = v.remove_tag_from_bookings(vec![ids[2]], trip).unwrap();
    assert_eq!(
        (removed.changed, removed.skipped_split),
        (vec![], vec![ids[2]])
    );
    assert_eq!(part_names(&v, ids[2]), vec![Vec::<String>::new(); 2]);
    assert!(matches!(
        v.set_part_tags(ids[2], "unknown".into(), vec![trip]),
        Err(CoreError::NotFound { .. })
    ));
    assert!(matches!(
        v.set_part_tags(ids[0], String::new(), vec![trip]),
        Err(CoreError::NotFound { .. })
    ));
    // a rule that adds tags leaves the split booking out, like a category rule
    v.save_rule(rule("Laden", "Laden", 0, vec![trip])).unwrap();
    v.apply_rules(false).unwrap();
    assert_eq!(
        listed(
            &v,
            BookingFilter {
                tag_ids: vec![trip],
                ..Default::default()
            }
        ),
        [ids[0], ids[1]]
    );
}

#[test]
fn a_typed_tag_is_created_only_for_a_booking_that_can_carry_it() {
    let dir = TempDir::new("part-tags-named");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    split(&v, ids[2], &[-100, -200]);
    let tag_names =
        |v: &Vault| -> Vec<String> { v.list_tags().unwrap().into_iter().map(|t| t.name).collect() };

    // nothing that could carry it (no booking, only split ones): the new tag is not created
    let none = v
        .add_tag_named_to_bookings(vec![], "Urlaub".into(), String::new())
        .unwrap();
    assert_eq!((none.tag_id, none.changed), (None, vec![]));
    let none = v
        .add_tag_named_to_bookings(vec![ids[2]], "Urlaub".into(), "#FF9500".into())
        .unwrap();
    assert_eq!(none.tag_id, None);
    assert_eq!((none.changed, none.skipped_split), (vec![], vec![ids[2]]));
    assert!(tag_names(&v).is_empty());

    // a selection with one that can carry it: created with the colour, the split one reported
    let added = v
        .add_tag_named_to_bookings(vec![ids[0], ids[2]], " Urlaub ".into(), "#ff9500".into())
        .unwrap();
    let trip = added.tag_id.unwrap();
    let stamped: Vec<i64> = v
        .db()
        .unwrap()
        .prepare("SELECT id FROM transactions WHERE tags_ms > 0 ORDER BY id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert!(stamped.contains(&ids[0]) && !stamped.contains(&ids[1]));
    assert_eq!(
        (added.changed, added.skipped_split),
        (vec![ids[0]], vec![ids[2]])
    );
    let tags = v.list_tags().unwrap();
    assert_eq!(
        (
            tags[0].id,
            tags[0].name.as_str(),
            tags[0].color_hex.as_str()
        ),
        (trip, "Urlaub", "#FF9500")
    );

    // a known name in another case is that tag, also for only split bookings; its colour stays
    let known = v
        .add_tag_named_to_bookings(vec![ids[1], ids[2]], "urlaub".into(), "#000000".into())
        .unwrap();
    assert_eq!(known.tag_id, Some(trip));
    assert_eq!(known.changed, [ids[1]]);
    let again = v
        .add_tag_named_to_bookings(vec![ids[2]], "URLAUB".into(), String::new())
        .unwrap();
    assert_eq!((again.tag_id, again.changed), (Some(trip), vec![]));
    assert_eq!(tag_names(&v), ["Urlaub"]);
    assert_eq!(v.list_tags().unwrap()[0].color_hex, "#FF9500");
    assert_eq!(part_names(&v, ids[2]), vec![Vec::<String>::new(); 2]);
}

#[test]
fn split_edits_carry_the_tags() {
    let dir = TempDir::new("part-tags-edit");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let tax = v.create_tag("Steuer".into(), String::new()).unwrap().id;
    v.set_booking_tags(ids[2], vec![trip]).unwrap();
    let uuids = split(&v, ids[2], &[-100, -200]);
    v.set_part_tags(ids[2], uuids[1].clone(), vec![trip, tax])
        .unwrap();

    // the second part goes, two new ones come: they get the tags every part shared
    v.set_transaction_splits(
        ids[2],
        vec![
            part(Some(&uuids[0]), None, -100),
            part(None, None, -150),
            part(None, None, -50),
        ],
    )
    .unwrap();
    assert_eq!(part_names(&v, ids[2]), [["Urlaub"], ["Urlaub"], ["Urlaub"]]);
    assert!(
        totals(&v, BookingFilter::default())
            .iter()
            .all(|t| t.0 != Some(tax))
    );

    // without parts the booking keeps the tags of all of them
    let first = v.list_transaction_splits(ids[2]).unwrap()[0].uuid.clone();
    v.set_part_tags(ids[2], first, vec![tax]).unwrap();
    v.replace_split_with_category(ids[2], None).unwrap();
    let b = booking(&v, BookingFilter::default(), ids[2]).unwrap();
    assert_eq!(names(&b.tags), ["Urlaub", "Steuer"]);
    assert!(b.parts.is_empty());
    v.set_booking_tags(ids[2], vec![]).unwrap();
}

#[test]
fn step_68_moves_the_tags_of_split_bookings_to_their_parts() {
    let conn = Connection::open_in_memory().unwrap();
    conn.execute_batch(
        "CREATE TABLE transactions(id INTEGER PRIMARY KEY);
         CREATE TABLE transaction_splits(id INTEGER PRIMARY KEY, transaction_id INTEGER, uuid TEXT);
         CREATE TABLE tags(id INTEGER PRIMARY KEY, deleted_ms INTEGER);
         CREATE TABLE transaction_tags(transaction_id INTEGER NOT NULL, tag_id INTEGER NOT NULL,
             PRIMARY KEY (transaction_id, tag_id)) WITHOUT ROWID;
         INSERT INTO transactions VALUES (1), (2);
         INSERT INTO tags VALUES (5, NULL), (6, NULL);
         INSERT INTO transaction_splits VALUES (1, 2, 'p1'), (2, 2, 'p2');
         INSERT INTO transaction_tags VALUES (1, 5), (2, 5), (2, 6);",
    )
    .unwrap();
    super::part_tags(&conn).unwrap();
    super::part_tags(&conn).unwrap();
    let rows: Vec<(i64, String, i64)> = conn
        .prepare("SELECT transaction_id, part_uuid, tag_id FROM transaction_tags ORDER BY 1, 2, 3")
        .unwrap()
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    let row = |b: i64, p: &str, t: i64| (b, p.to_string(), t);
    assert_eq!(
        rows,
        [
            row(1, "", 5),
            row(2, "p1", 5),
            row(2, "p1", 6),
            row(2, "p2", 5),
            row(2, "p2", 6)
        ]
    );
}

#[test]
fn a_merge_fits_the_tags_to_the_parts_that_stay() {
    let dir = TempDir::new("part-tags-merge");
    let a = open(&dir, "a.db");
    let b = open(&dir, "b.db");
    let ids_a = seed(&a, 3);
    let ids_b = seed(&b, 3);
    let trip = a.create_tag("Urlaub".into(), String::new()).unwrap().id;
    // device A tags the whole booking last, device B split it before without tags
    a.set_booking_tags(ids_a[2], vec![trip]).unwrap();
    split(&b, ids_b[2], &[-100, -200]);
    let stamp = |v: &Vault, id: i64, column: &str, ms: i64| {
        v.db()
            .unwrap()
            .execute(
                &format!("UPDATE transactions SET {column} = ?2 WHERE id = ?1"),
                params![id, ms],
            )
            .unwrap();
    };
    stamp(&a, ids_a[2], "tags_ms", 2_000);
    stamp(&b, ids_b[2], "splits_ms", 1_000);
    stamp(&b, ids_b[2], "tags_ms", 1_000);

    merge(&b, &a);
    merge(&a, &b);
    for (v, id) in [(&a, ids_a[2]), (&b, ids_b[2])] {
        assert_eq!(part_names(v, id), [["Urlaub"], ["Urlaub"]]);
        let whole: i64 = v
            .db()
            .unwrap()
            .query_row(
                "SELECT count(*) FROM transaction_tags WHERE transaction_id = ?1 AND part_uuid = ''",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(whole, 0);
    }
}

#[test]
fn a_part_keeps_its_tags_when_an_import_derives_its_identity() {
    let dir = TempDir::new("part-tags-rename");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let uuids = split(&v, ids[2], &[-100, -200]);
    v.set_part_tags(ids[2], uuids[0].clone(), vec![trip])
        .unwrap();
    let db = v.db().unwrap();
    // the derived identity replaces the random one; deriving it again keeps it
    for _ in 0..2 {
        crate::planning::derive_split_uuids(&db, ids[2]).unwrap();
    }
    drop(db);
    assert_ne!(v.list_transaction_splits(ids[2]).unwrap()[0].uuid, uuids[0]);
    assert_eq!(part_names(&v, ids[2]), vec![vec!["Urlaub"], vec![]]);
}

#[test]
fn a_merge_keeps_the_tags_of_parts_the_other_device_replaced() {
    let dir = TempDir::new("part-tags-merge-parts");
    let a = open(&dir, "a.db");
    let b = open(&dir, "b.db");
    let ids_a = seed(&a, 3);
    let ids_b = seed(&b, 3);
    let trip = a.create_tag("Urlaub".into(), String::new()).unwrap().id;
    // device A splits the booking and tags one part last; device B split it later on its
    // own, into parts of other identities, without tags
    let parts_a = split(&a, ids_a[2], &[-100, -200]);
    a.set_part_tags(ids_a[2], parts_a[0].clone(), vec![trip])
        .unwrap();
    let parts_b = split(&b, ids_b[2], &[-150, -150]);
    let stamp = |v: &Vault, id: i64, column: &str, ms: i64| {
        v.db()
            .unwrap()
            .execute(
                &format!("UPDATE transactions SET {column} = ?2 WHERE id = ?1"),
                params![id, ms],
            )
            .unwrap();
    };
    stamp(&a, ids_a[2], "splits_ms", 1_000);
    stamp(&a, ids_a[2], "tags_ms", 3_000);
    stamp(&b, ids_b[2], "splits_ms", 2_000);
    stamp(&b, ids_b[2], "tags_ms", 1_000);

    merge(&b, &a);
    merge(&a, &b);
    for (v, id) in [(&a, ids_a[2]), (&b, ids_b[2])] {
        let parts: Vec<String> = v
            .list_transaction_splits(id)
            .unwrap()
            .into_iter()
            .map(|p| p.uuid)
            .collect();
        assert_eq!(parts, parts_b);
        // B's parts win; A's tag stays on the booking, on every part
        assert_eq!(part_names(v, id), [["Urlaub"], ["Urlaub"]]);
    }
}

#[test]
fn printing_and_csv_narrow_split_parts_by_tag() {
    let dir = TempDir::new("part-tags-print");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let uuids = split(&v, ids[2], &[-100, -200]);
    v.set_part_tags(ids[2], uuids[0].clone(), vec![trip])
        .unwrap();
    let tagged = BookingFilter {
        tag_ids: vec![trip],
        ..Default::default()
    };
    let shown = booking(&v, tagged.clone(), ids[2])
        .unwrap()
        .shown_cents
        .unwrap();
    assert_eq!(shown, -100);
    let share = v
        .booking_kpi_shares_for_filter(vec![ids[2]], tagged.clone())
        .unwrap();
    assert_eq!(share[0].expense_cents.abs(), 100);

    let lines = |filter: BookingFilter| {
        v.export_booking_csv(crate::export::BookingCsvRequest {
            filter,
            booking_ids: Some(vec![ids[2]]),
            ..Default::default()
        })
        .unwrap()
        .text
        .lines()
        .count()
    };
    // one line per exported part: the tag filter keeps only the tagged one
    assert_eq!(lines(BookingFilter::default()), lines(tagged) + 1);
    // each part's line names its own tags
    let text = v
        .export_booking_csv(crate::export::BookingCsvRequest {
            booking_ids: Some(vec![ids[2]]),
            columns: crate::export::ExportCsvColumns {
                tags: true,
                ..Default::default()
            },
            ..Default::default()
        })
        .unwrap()
        .text;
    assert_eq!(text.matches("Urlaub").count(), 1, "{text}");
}

#[test]
fn a_part_renamed_by_the_merge_keeps_its_own_tags() {
    let dir = TempDir::new("part-tags-merge-collision");
    let a = open(&dir, "a.db");
    let b = open(&dir, "b.db");
    let ids_a = seed(&a, 3);
    let ids_b = seed(&b, 3);
    let trip = a.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let parts_a = split(&a, ids_a[1], &[-50, -150]);
    a.set_part_tags(ids_a[1], parts_a[0].clone(), vec![trip])
        .unwrap();
    // device B gives a part of another booking the same identity, and splits later: A's part
    // loses the identity and gets a new one in the merge
    split(&b, ids_b[2], &[-150, -150]);
    let db = b.db().unwrap();
    db.execute(
        "UPDATE transaction_splits SET uuid = ?2 WHERE transaction_id = ?1 AND position = 0",
        params![ids_b[2], parts_a[0]],
    )
    .unwrap();
    db.execute(
        "UPDATE transactions SET splits_ms = 9000000000000 WHERE id = ?1",
        [ids_b[2]],
    )
    .unwrap();
    drop(db);

    merge(&a, &b);
    let renamed = a.list_transaction_splits(ids_a[1]).unwrap();
    assert_ne!(renamed[0].uuid, parts_a[0]);
    assert_eq!(part_names(&a, ids_a[1]), vec![vec!["Urlaub"], vec![]]);
    assert_eq!(part_names(&a, ids_a[2]), vec![Vec::<String>::new(), vec![]]);
}

#[test]
fn a_tag_edit_wins_over_a_stamp_from_a_clock_ahead() {
    let dir = TempDir::new("part-tags-stamp");
    let v = open(&dir, "a.db");
    let ids = seed(&v, 3);
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    let uuids = split(&v, ids[2], &[-100, -200]);
    let ahead = 9_000_000_000_000_i64;
    let tags_ms = || -> i64 {
        v.db()
            .unwrap()
            .query_row(
                "SELECT tags_ms FROM transactions WHERE id = ?1",
                [ids[2]],
                |r| r.get(0),
            )
            .unwrap()
    };
    // another device whose clock runs ahead tagged it last
    v.db()
        .unwrap()
        .execute(
            "UPDATE transactions SET tags_ms = ?2 WHERE id = ?1",
            params![ids[2], ahead],
        )
        .unwrap();
    v.set_part_tags(ids[2], uuids[0].clone(), vec![trip])
        .unwrap();
    assert!(tags_ms() > ahead);
}

#[test]
fn editor_saves_new_parts_and_tag_edits_atomically() {
    use crate::models::TaggedSplitInput;
    let dir = TempDir::new("editor-part-tags");
    let v = open(&dir, "a.db");
    let id = seed(&v, 1)[0];
    let trip = v.create_tag("Urlaub".into(), String::new()).unwrap().id;
    v.set_booking_tags(id, vec![trip]).unwrap();
    let initial = v.split_editor_state(id).unwrap();
    assert_eq!(initial.common_tag_ids, [trip]);
    assert!(initial.parts.is_empty());
    let rows = |tags| {
        vec![
            TaggedSplitInput {
                part: part(None, None, -70),
                tag_ids: None,
            },
            TaggedSplitInput {
                part: part(None, None, -30),
                tag_ids: Some(tags),
            },
        ]
    };
    assert!(v.save_tagged_splits(id, rows(vec![-1])).is_err());
    assert!(v.split_editor_state(id).unwrap().parts.is_empty());
    v.save_tagged_splits(id, rows(vec![])).unwrap();
    let saved = v.split_editor_state(id).unwrap();
    assert!(saved.common_tag_ids.is_empty());
    assert_eq!(saved.tags_by_uuid[&saved.parts[0].uuid], [trip]);
    assert!(!saved.tags_by_uuid.contains_key(&saved.parts[1].uuid));
    assert!(totals(&v, BookingFilter::default()).contains(&(Some(trip), 1, -70)));
}
