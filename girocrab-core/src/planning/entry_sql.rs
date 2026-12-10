//! The SQL for the *entries* of a booking: a split booking counts by its parts, any other
//! booking as a whole (#2885). Written once here; the aggregates and filters build on it.

/// True for a split booking `t` (alias), which counts by its parts instead of as a whole.
pub(crate) fn is_split(t: &str) -> String {
    format!("EXISTS (SELECT 1 FROM transaction_splits sp WHERE sp.transaction_id = {t}.id)")
}

/// `amount` minus the refunds netted on entry `part_uuid` (a SQL string literal or column,
/// `''` = the whole booking); plain `amount` when refunds are not netted.
fn netted(amount: &str, part_uuid: &str, scope: Option<&str>) -> String {
    match scope {
        Some(scope) => format!("{amount} - refund_offset(t.id, {part_uuid}, {scope})"),
        None => amount.to_string(),
    }
}

/// The amount of a booking without parts (`t`), refunds netted under `scope`.
pub(crate) fn whole_amount(scope: Option<&str>) -> String {
    netted("t.amount_cents", "''", scope)
}

/// Like [`whole_amount`], but netting the offsets of every entry of the booking.
pub(crate) fn whole_amount_total(scope: Option<&str>) -> String {
    match scope {
        Some(scope) => format!("t.amount_cents - refund_offset_total(t.id, {scope})"),
        None => "t.amount_cents".to_string(),
    }
}

/// The amount of the part with alias `part` (a row of `transaction_splits`), refunds netted.
pub(crate) fn part_amount(part: &str, scope: Option<&str>) -> String {
    netted(
        &format!("{part}.amount_cents"),
        &format!("{part}.uuid"),
        scope,
    )
}

/// Condition "booking `t` belongs to the categories `cat_match`" (e.g. `= ?3`, `IS NULL`):
/// an unsplit booking by its own category, a split booking only by the categories of its parts.
pub(crate) fn category_match(cat_match: &str) -> String {
    format!(
        "((t.category_id {cat_match} AND NOT {}) \
         OR EXISTS (SELECT 1 FROM transaction_splits sp WHERE sp.transaction_id = t.id AND sp.category_id {cat_match}))",
        is_split("t")
    )
}

/// SQL value: the number of bookings of `t` matching `condition` that have an entry without a
/// category (an unsplit booking without one, or a split booking with such a part).
pub(crate) fn uncategorised_count(condition: &str) -> String {
    format!(
        "(SELECT count(*) FROM transactions t WHERE {condition} AND t.category_id IS NULL AND NOT {})
         + (SELECT count(DISTINCT sp.transaction_id) FROM transaction_splits sp
                JOIN transactions t ON t.id = sp.transaction_id
                WHERE {condition} AND sp.category_id IS NULL)",
        is_split("t")
    )
}

/// Prepared statement for the entries of booking `?1` in the attached `schema` (`main.`):
/// rows `(part_uuid, amount_cents)`, one per part, or `('', amount)` when it has no parts.
pub(crate) fn entries_sql(schema: &str) -> String {
    let (splits, transactions) = (
        format!("{schema}transaction_splits"),
        format!("{schema}transactions"),
    );
    format!(
        "SELECT uuid,amount_cents FROM {splits} WHERE transaction_id=?1
        UNION ALL SELECT '',amount_cents FROM {transactions} t WHERE t.id=?1
        AND NOT EXISTS(SELECT 1 FROM {splits} sp WHERE sp.transaction_id = t.id)"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::Connection;

    fn conn() -> Connection {
        let conn = Connection::open_in_memory().unwrap();
        conn.execute_batch(
            "CREATE TABLE transactions(id INTEGER PRIMARY KEY, account_id INTEGER, category_id INTEGER,
                amount_cents INTEGER NOT NULL, deleted_ms INTEGER);
             CREATE TABLE transaction_splits(id INTEGER PRIMARY KEY, transaction_id INTEGER, category_id INTEGER,
                amount_cents INTEGER NOT NULL, uuid TEXT NOT NULL);
             INSERT INTO transactions VALUES (1,10,5,-100,NULL),(2,10,NULL,-200,NULL),(3,10,5,-100,NULL),
                (4,10,NULL,-300,NULL),(5,11,5,-50,7);
             INSERT INTO transaction_splits VALUES
                (1,3,5,-40,'p1'),(2,3,NULL,-60,'p2'),(3,5,NULL,-10,'p3');",
        )
        .unwrap();
        conn
    }

    #[test]
    fn entries_are_the_parts_or_the_whole_booking() {
        let conn = conn();
        let mut stmt = conn.prepare(&entries_sql("main.")).unwrap();
        let mut rows = |id: i64| {
            stmt.query_map([id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)))
                .unwrap()
                .collect::<Result<Vec<_>, _>>()
                .unwrap()
        };
        assert_eq!(rows(1), vec![(String::new(), -100)]);
        assert_eq!(
            rows(3),
            vec![("p1".to_string(), -40), ("p2".to_string(), -60)]
        );
        // parts are listed without a condition on the booking itself, as before
        assert_eq!(rows(5), vec![("p3".to_string(), -10)]);
    }

    #[test]
    fn uncategorised_counts_a_split_booking_once() {
        let conn = conn();
        let count = |condition: &str| -> i64 {
            conn.query_row(
                &format!("SELECT {}", uncategorised_count(condition)),
                [],
                |r| r.get(0),
            )
            .unwrap()
        };
        // bookings 2, 3 (one part without category) and 4; 1 and the deleted 5 stay out
        assert_eq!(count("t.account_id = 10 AND t.deleted_ms IS NULL"), 3);
        assert_eq!(count("t.account_id = 11 AND t.deleted_ms IS NULL"), 0);
    }
}
