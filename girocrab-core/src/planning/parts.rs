//! Reading the parts of split bookings (#2885): the one query every reader of stored parts
//! goes through. No joins here; callers look up what else they need.

use std::collections::HashMap;

use rusqlite::Connection;

use crate::error::CoreResult;

/// One part of a split booking as stored.
pub(crate) struct Part {
    pub id: i64,
    pub transaction_id: i64,
    pub uuid: String,
    pub category_id: Option<i64>,
    pub amount_cents: i64,
    pub note: String,
}

/// Which bookings' parts to read.
pub(crate) enum Of<'a> {
    All,
    Ids(&'a [i64]),
}

/// Ids per statement: SQLite's host parameter limit is far lower than a page of ids can be long,
/// and an inline list keeps the statement cached per length only up to here.
const CHUNK: usize = 500;

/// The parts of the bookings `of` in the attached `schema` ("main", "other", …), by booking, in
/// their order (`position`, then `id`). Bookings without parts have no entry.
pub(crate) fn load(
    conn: &Connection,
    schema: &str,
    of: Of<'_>,
) -> CoreResult<HashMap<i64, Vec<Part>>> {
    let mut out: HashMap<i64, Vec<Part>> = HashMap::new();
    let chunks: Vec<&[i64]> = match of {
        Of::All => vec![&[]],
        Of::Ids([]) => return Ok(out),
        Of::Ids(ids) => ids.chunks(CHUNK).collect(),
    };
    for chunk in chunks {
        let where_sql = if chunk.is_empty() {
            String::new()
        } else {
            let ids: Vec<String> = chunk.iter().map(i64::to_string).collect();
            format!(" WHERE transaction_id IN ({})", ids.join(","))
        };
        let mut stmt = conn.prepare(&format!(
            "SELECT id, transaction_id, uuid, category_id, amount_cents, note
               FROM {schema}.transaction_splits{where_sql} ORDER BY position, id"
        ))?;
        let rows = stmt.query_map([], |r| {
            Ok(Part {
                id: r.get(0)?,
                transaction_id: r.get(1)?,
                uuid: r.get(2)?,
                category_id: r.get(3)?,
                amount_cents: r.get(4)?,
                note: r.get(5)?,
            })
        })?;
        for row in rows {
            let part = row?;
            out.entry(part.transaction_id).or_default().push(part);
        }
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use rusqlite::params;

    use super::*;
    use crate::models::TransactionSplitInput;
    use crate::test_support::TempDir;
    use crate::vault::Vault;

    fn input(category: Option<i64>, amount: i64, note: &str) -> TransactionSplitInput {
        TransactionSplitInput {
            uuid: None,
            category_id: category,
            amount_cents: amount,
            note: note.to_owned(),
        }
    }

    fn vault_with_parts() -> (Arc<Vault>, Vec<i64>) {
        let dir = TempDir::new("split-parts-loader");
        let v = Vault::open(
            dir.join("v.db").to_string_lossy().to_string(),
            vec![7u8; 32],
        )
        .unwrap();
        v.seed_demo_data().unwrap();
        let db = v.db().unwrap();
        let mut ids = vec![];
        // each booking's amount is the sum of its parts, as a split booking requires
        let amounts: [[i64; 2]; 3] = [[-3000, -6000], [-9000, -2000], [-4000, -5000]];
        for (i, amounts) in amounts.iter().enumerate() {
            db.execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, category_source)
                 SELECT id, ?1, '2024-03-05', ?2, 'Shop', 'none' FROM accounts LIMIT 1",
                params![format!("split-{i}"), amounts.iter().sum::<i64>()],
            )
            .unwrap();
            ids.push(db.last_insert_rowid());
        }
        // unsplit bookings
        for i in 0..2 {
            db.execute(
                "INSERT INTO transactions(account_id, external_id, booking_date, amount_cents, counterparty, category_source)
                 SELECT id, ?1, '2024-03-05', -100, 'Kiosk', 'none' FROM accounts LIMIT 1",
                params![format!("plain-{i}")],
            )
            .unwrap();
            ids.push(db.last_insert_rowid());
        }
        drop(db);
        // `set_transaction_splits` takes the vault's lock: not while `db` is held
        for (tx, amounts) in ids.iter().zip(amounts) {
            v.set_transaction_splits(
                *tx,
                amounts
                    .iter()
                    .enumerate()
                    .map(|(n, a)| input(None, *a, &format!("note {n}")))
                    .collect(),
            )
            .unwrap();
        }
        let db = v.db().unwrap();
        // positions as stored, the second part first
        for tx in [&ids[0], &ids[2]] {
            db.execute(
                "UPDATE transaction_splits SET position = 1 - position WHERE transaction_id = ?1",
                [tx],
            )
            .unwrap();
        }
        drop(db);
        (v, ids)
    }

    fn amounts(parts: &[Part]) -> Vec<(i64, &str)> {
        parts
            .iter()
            .map(|p| (p.amount_cents, p.note.as_str()))
            .collect()
    }

    #[test]
    fn parts_come_back_in_order_only_for_the_asked_bookings() {
        let (v, ids) = vault_with_parts();
        let db = v.db().unwrap();
        let parts = load(&db, "main", Of::Ids(&ids)).unwrap();
        assert_eq!(parts.len(), 3, "unsplit bookings have no entry");
        assert!(
            parts[&ids[0]][0].id > parts[&ids[0]][1].id,
            "order is position, not id"
        );
        assert!(parts[&ids[0]].iter().all(|p| !p.uuid.is_empty()));
        assert_eq!(
            amounts(&parts[&ids[0]]),
            vec![(-6000, "note 1"), (-3000, "note 0")]
        );
        assert_eq!(
            amounts(&parts[&ids[1]]),
            vec![(-9000, "note 0"), (-2000, "note 1")]
        );
        assert!(!parts.contains_key(&ids[3]));
        let part = &parts[&ids[2]][0];
        assert_eq!((part.transaction_id, part.category_id), (ids[2], None));
    }

    #[test]
    fn asked_ids_across_chunks_and_unknown_or_empty_ids() {
        let (v, ids) = vault_with_parts();
        let db = v.db().unwrap();
        let mut asked: Vec<i64> = (10_000..10_000 + 2 * CHUNK as i64).collect();
        asked.push(ids[1]);
        asked.push(ids[0]);
        asked.extend(&ids[3..]);
        let parts = load(&db, "main", Of::Ids(&asked)).unwrap();
        assert_eq!(parts.len(), 2);
        assert_eq!(
            amounts(&parts[&ids[0]]),
            vec![(-6000, "note 1"), (-3000, "note 0")]
        );
        assert!(load(&db, "main", Of::Ids(&[])).unwrap().is_empty());
    }

    #[test]
    fn all_reads_every_part_once() {
        let (v, ids) = vault_with_parts();
        let db = v.db().unwrap();
        let parts = load(&db, "main", Of::All).unwrap();
        // the demo data brings split bookings of its own
        assert!(parts.len() > 3);
        assert_eq!(
            amounts(&parts[&ids[2]]),
            vec![(-5000, "note 1"), (-4000, "note 0")]
        );
        let stored: i64 = db
            .query_row("SELECT count(*) FROM transaction_splits", [], |r| r.get(0))
            .unwrap();
        assert_eq!(parts.values().map(Vec::len).sum::<usize>(), stored as usize);
    }
}
